/*
 * CastTapDriver.c
 *
 * CoreAudio AudioServerPlugIn (HAL virtual audio driver) for CastTap.
 *
 * Exposes persistent, dynamically-configurable virtual stereo output devices
 * (one per configured Google Nest speaker or speaker group) along with paired
 * hidden stereo capture devices (kAudioDevicePropertyIsHidden = 1) so the
 * CastTap menu bar app can capture audio routed to each virtual speaker
 * without cluttering System Settings -> Sound -> Input.
 *
 * Configuration is pushed from the user-space app via custom plugin property
 * 'ctcf' (CFStringRef: newline-separated "<stableId>\t<displayName>") and
 * persisted via AudioServerPlugInHostInterface::WriteToStorage so devices
 * survive reboots, offline speakers, and network changes.
 */

#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <dispatch/dispatch.h>
#include <mach/mach_time.h>
#include <math.h>
#include <os/log.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

//==================================================================================================
// Constants
//==================================================================================================

#define kPlugIn_BundleID                "com.casttap.driver"
#define kPlugIn_FactoryUUID             "A7F2C91E-4D6B-4E2A-9B3C-1F8E5A2D7C40"
#define kDriver_VersionString           "1.0.0"

// Custom plugin properties on kAudioObjectPlugInObject (1)
#define kCastTapPropertyDeviceConfig  ((AudioObjectPropertySelector)'ctcf')
#define kCastTapPropertyDriverVersion ((AudioObjectPropertySelector)'ctvr')
#define kCastTapPropertyLatencyMs     ((AudioObjectPropertySelector)'ctlt')

static const AudioServerPlugInCustomPropertyInfo kPlugInCustomProperties[] = {
    {
        kCastTapPropertyDeviceConfig,
        kAudioServerPlugInCustomPropertyDataTypeCFString,
        kAudioServerPlugInCustomPropertyDataTypeNone
    },
    {
        kCastTapPropertyDriverVersion,
        kAudioServerPlugInCustomPropertyDataTypeCFString,
        kAudioServerPlugInCustomPropertyDataTypeNone
    },
    {
        kCastTapPropertyLatencyMs,
        kAudioServerPlugInCustomPropertyDataTypeCFString,
        kAudioServerPlugInCustomPropertyDataTypeNone
    }
};

#define kStorageKeyDeviceConfig         CFSTR("device_config_v1")
#define kStorageKeyLatencyMs            CFSTR("latency_ms_v1")

#define kMaxVirtualDevices              16
#define kSampleRate                     48000.0
#define kChannelCount                   2
#define kRingBufferFrames               16384   // ~341ms at 48kHz, power of 2
#define kRingBufferMask                 (kRingBufferFrames - 1)
#define kZeroTimeStampPeriod            kRingBufferFrames
#define kMaxBufferedLagFrames           1536    // ~32ms max lag before catch-up
#define kTargetLeadFrames               512     // ~10.7ms target lead after catch-up
#define kDefaultLatencyMs               1200    // Default A/V lip-sync compensation (ms)
#define kMaxLatencyMs                   5000

#define kVolumeMinDB                    (-60.0f)
#define kVolumeMaxDB                    (0.0f)

// Object ID offsets within a slot's baseObjectID
enum {
    kSlotOffset_OutputDevice   = 0,
    kSlotOffset_OutputStream   = 1,
    kSlotOffset_VolumeControl  = 2,
    kSlotOffset_MuteControl    = 3,
    kSlotOffset_CaptureDevice  = 4,
    kSlotOffset_CaptureStream  = 5,
    kSlotObjectCount           = 6,
    kSlotIDStride              = 16
};

//==================================================================================================
// Data Structures
//==================================================================================================

typedef struct {
    atomic_bool     active;
    AudioObjectID   baseObjectID;

    char            stableId[128];
    char            displayName[256];

    // Volume & mute state on the visible output device
    Float32         volumeScalar;       // 0.0 .. 1.0
    UInt32          isMuted;            // 0 or 1

    // IO client tracking (protected by gStateMutex; read atomically by realtime/queries)
    UInt32          outputIOClients;
    UInt32          captureIOClients;
    atomic_bool     outputRunning;

    // Shared lock-free clock anchor for both output and capture devices in this slot
    uint64_t        anchorHostTime;

    // Lock-free SPSC interleaved stereo Float32 ring buffer (output writes, capture reads)
    atomic_uint_fast64_t writeFrameIndex;
    atomic_uint_fast64_t readFrameIndex;
    Float32         ringBuffer[kRingBufferFrames * kChannelCount];
} VirtualDeviceSlot;

//==================================================================================================
// Global Plugin State
//==================================================================================================

static pthread_mutex_t              gStateMutex = PTHREAD_MUTEX_INITIALIZER;
static UInt32                       gPlugIn_RefCount = 0;
static AudioServerPlugInHostRef     gPlugIn_Host = NULL;
static Float64                      gHostTicksPerFrame = 0.0;
static AudioObjectID                gNextBaseObjectID = 100;
static VirtualDeviceSlot            gSlots[kMaxVirtualDevices];
static CFStringRef                  gCurrentConfigString = NULL;
static UInt32                       gLatencyMs = kDefaultLatencyMs;

static UInt32 ParseLatencyMs(CFStringRef str) {
    if (str == NULL) return kDefaultLatencyMs;
    char buf[32];
    if (!CFStringGetCString(str, buf, sizeof(buf), kCFStringEncodingUTF8)) {
        return kDefaultLatencyMs;
    }
    long parsed = strtol(buf, NULL, 10);
    if (parsed < 0) parsed = 0;
    if (parsed > kMaxLatencyMs) parsed = kMaxLatencyMs;
    return (UInt32)parsed;
}

//==================================================================================================
// Utility Helpers
//==================================================================================================

static Float32 ScalarToDecibels(Float32 scalar) {
    if (scalar <= 0.0f) return kVolumeMinDB;
    if (scalar >= 1.0f) return kVolumeMaxDB;
    // Perceptually smooth linear-in-dB curve matching macOS volume feel
    return kVolumeMinDB + scalar * (kVolumeMaxDB - kVolumeMinDB);
}

static Float32 DecibelsToScalar(Float32 db) {
    if (db <= kVolumeMinDB) return 0.0f;
    if (db >= kVolumeMaxDB) return 1.0f;
    return (db - kVolumeMinDB) / (kVolumeMaxDB - kVolumeMinDB);
}

static void FillStreamBasicDescription(AudioStreamBasicDescription* outDesc) {
    memset(outDesc, 0, sizeof(AudioStreamBasicDescription));
    outDesc->mSampleRate       = kSampleRate;
    outDesc->mFormatID         = kAudioFormatLinearPCM;
    outDesc->mFormatFlags      = kAudioFormatFlagIsFloat | kAudioFormatFlagsNativeEndian | kAudioFormatFlagIsPacked;
    outDesc->mBytesPerPacket   = sizeof(Float32) * kChannelCount;
    outDesc->mFramesPerPacket  = 1;
    outDesc->mBytesPerFrame    = sizeof(Float32) * kChannelCount;
    outDesc->mChannelsPerFrame = kChannelCount;
    outDesc->mBitsPerChannel   = 32;
}

static CFStringRef CreateOutputUID(const VirtualDeviceSlot* slot) {
    return CFStringCreateWithFormat(kCFAllocatorDefault, NULL, CFSTR("com.casttap.output.%s"), slot->stableId);
}

static CFStringRef CreateCaptureUID(const VirtualDeviceSlot* slot) {
    return CFStringCreateWithFormat(kCFAllocatorDefault, NULL, CFSTR("com.casttap.capture.%s"), slot->stableId);
}

static CFStringRef CreateCaptureName(const VirtualDeviceSlot* slot) {
    return CFStringCreateWithFormat(kCFAllocatorDefault, NULL, CFSTR("%s (Capture)"), slot->displayName);
}

static void NotifyPropertiesChangedAsync(AudioObjectID objectID,
                                         UInt32 numAddresses,
                                         const AudioObjectPropertyAddress* addresses) {
    if (gPlugIn_Host == NULL || numAddresses == 0) {
        return;
    }
    AudioObjectPropertyAddress* copy = (AudioObjectPropertyAddress*)malloc(sizeof(AudioObjectPropertyAddress) * numAddresses);
    if (copy == NULL) {
        return;
    }
    memcpy(copy, addresses, sizeof(AudioObjectPropertyAddress) * numAddresses);
    AudioServerPlugInHostRef host = gPlugIn_Host;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        host->PropertiesChanged(host, objectID, numAddresses, copy);
        free(copy);
    });
}

// Lock-free lookup safe for both real-time IO and property queries
static VirtualDeviceSlot* FindSlotForObjectID(AudioObjectID objID, int* outOffset) {
    if (objID < 100) {
        return NULL;
    }
    for (int i = 0; i < kMaxVirtualDevices; ++i) {
        if (atomic_load_explicit(&gSlots[i].active, memory_order_acquire)) {
            AudioObjectID base = gSlots[i].baseObjectID;
            if (objID >= base && objID < base + kSlotObjectCount) {
                if (outOffset != NULL) {
                    *outOffset = (int)(objID - base);
                }
                return &gSlots[i];
            }
        }
    }
    return NULL;
}

//==================================================================================================
// Configuration Parsing & Application
//==================================================================================================

typedef struct {
    char stableId[128];
    char displayName[256];
} ParsedDeviceEntry;

static int ParseConfigString(CFStringRef configStr, ParsedDeviceEntry* outEntries, int maxEntries) {
    if (configStr == NULL) {
        return 0;
    }
    CFIndex len = CFStringGetLength(configStr);
    if (len == 0) {
        return 0;
    }
    CFIndex maxBuf = CFStringGetMaximumSizeForEncoding(len, kCFStringEncodingUTF8) + 1;
    char* utf8 = (char*)malloc((size_t)maxBuf);
    if (utf8 == NULL) {
        return 0;
    }
    if (!CFStringGetCString(configStr, utf8, maxBuf, kCFStringEncodingUTF8)) {
        free(utf8);
        return 0;
    }

    int count = 0;
    char* cursor = utf8;
    while (*cursor != '\0' && count < maxEntries) {
        char* lineEnd = strchr(cursor, '\n');
        if (lineEnd != NULL) {
            *lineEnd = '\0';
        }
        // Strip trailing \r
        size_t lineLen = strlen(cursor);
        if (lineLen > 0 && cursor[lineLen - 1] == '\r') {
            cursor[lineLen - 1] = '\0';
        }
        char* tab = strchr(cursor, '\t');
        if (tab != NULL) {
            *tab = '\0';
            const char* idPart = cursor;
            const char* namePart = tab + 1;
            if (idPart[0] != '\0' && namePart[0] != '\0') {
                // Deduplicate by stableId
                bool dup = false;
                for (int k = 0; k < count; ++k) {
                    if (strcmp(outEntries[k].stableId, idPart) == 0) {
                        dup = true;
                        break;
                    }
                }
                if (!dup) {
                    strlcpy(outEntries[count].stableId, idPart, sizeof(outEntries[count].stableId));
                    strlcpy(outEntries[count].displayName, namePart, sizeof(outEntries[count].displayName));
                    count++;
                }
            }
        }
        if (lineEnd == NULL) {
            break;
        }
        cursor = lineEnd + 1;
    }

    free(utf8);
    return count;
}

// Must be called with gStateMutex held.
// Returns true if device list changed; fills renamedIDs if any existing device was renamed.
static void ApplyConfigLocked(CFStringRef newConfig,
                              bool* outListChanged,
                              AudioObjectID* outRenamedIDs,
                              int* outRenamedCount) {
    ParsedDeviceEntry entries[kMaxVirtualDevices];
    int entryCount = ParseConfigString(newConfig, entries, kMaxVirtualDevices);

    bool listChanged = false;
    int renamedCount = 0;

    // 1. Deactivate any existing slots no longer present in entries
    for (int i = 0; i < kMaxVirtualDevices; ++i) {
        if (!atomic_load_explicit(&gSlots[i].active, memory_order_relaxed)) {
            continue;
        }
        bool stillPresent = false;
        for (int e = 0; e < entryCount; ++e) {
            if (strcmp(gSlots[i].stableId, entries[e].stableId) == 0) {
                stillPresent = true;
                // Update name in place if renamed
                if (strcmp(gSlots[i].displayName, entries[e].displayName) != 0) {
                    strlcpy(gSlots[i].displayName, entries[e].displayName, sizeof(gSlots[i].displayName));
                    if (renamedCount < kMaxVirtualDevices * 2) {
                        outRenamedIDs[renamedCount++] = gSlots[i].baseObjectID + kSlotOffset_OutputDevice;
                        outRenamedIDs[renamedCount++] = gSlots[i].baseObjectID + kSlotOffset_CaptureDevice;
                    }
                }
                break;
            }
        }
        if (!stillPresent) {
            atomic_store_explicit(&gSlots[i].active, false, memory_order_release);
            atomic_store_explicit(&gSlots[i].outputRunning, false, memory_order_relaxed);
            gSlots[i].outputIOClients = 0;
            gSlots[i].captureIOClients = 0;
            listChanged = true;
        }
    }

    // 2. Add new slots for entries not yet present
    for (int e = 0; e < entryCount; ++e) {
        bool exists = false;
        for (int i = 0; i < kMaxVirtualDevices; ++i) {
            if (atomic_load_explicit(&gSlots[i].active, memory_order_relaxed) &&
                strcmp(gSlots[i].stableId, entries[e].stableId) == 0) {
                exists = true;
                break;
            }
        }
        if (exists) {
            continue;
        }
        // Find a free slot
        int freeIdx = -1;
        for (int i = 0; i < kMaxVirtualDevices; ++i) {
            if (!atomic_load_explicit(&gSlots[i].active, memory_order_relaxed)) {
                freeIdx = i;
                break;
            }
        }
        if (freeIdx < 0) {
            break;
        }
        VirtualDeviceSlot* slot = &gSlots[freeIdx];
        slot->baseObjectID = gNextBaseObjectID;
        gNextBaseObjectID += kSlotIDStride;
        strlcpy(slot->stableId, entries[e].stableId, sizeof(slot->stableId));
        strlcpy(slot->displayName, entries[e].displayName, sizeof(slot->displayName));
        slot->volumeScalar = 0.7f;
        slot->isMuted = 0;
        slot->outputIOClients = 0;
        slot->captureIOClients = 0;
        atomic_store_explicit(&slot->outputRunning, false, memory_order_relaxed);
        slot->anchorHostTime = mach_absolute_time();
        atomic_store_explicit(&slot->writeFrameIndex, 0, memory_order_relaxed);
        atomic_store_explicit(&slot->readFrameIndex, 0, memory_order_relaxed);
        memset(slot->ringBuffer, 0, sizeof(slot->ringBuffer));

        atomic_store_explicit(&slot->active, true, memory_order_release);
        listChanged = true;
    }

    if (gCurrentConfigString != NULL) {
        CFRelease(gCurrentConfigString);
    }
    if (newConfig != NULL) {
        gCurrentConfigString = CFStringCreateCopy(kCFAllocatorDefault, newConfig);
    } else {
        gCurrentConfigString = CFSTR("");
        CFRetain(gCurrentConfigString);
    }

    if (outListChanged) *outListChanged = listChanged;
    if (outRenamedCount) *outRenamedCount = renamedCount;
}

//==================================================================================================
// Forward Declarations of AudioServerPlugInDriverInterface Methods
//==================================================================================================

static HRESULT  CastTap_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface);
static ULONG    CastTap_AddRef(void* inDriver);
static ULONG    CastTap_Release(void* inDriver);
static OSStatus CastTap_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost);
static OSStatus CastTap_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID);
static OSStatus CastTap_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID);
static OSStatus CastTap_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus CastTap_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo);
static OSStatus CastTap_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);
static OSStatus CastTap_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo);
static Boolean  CastTap_HasProperty(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress);
static OSStatus CastTap_IsPropertySettable(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable);
static OSStatus CastTap_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32* outDataSize);
static OSStatus CastTap_GetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, UInt32* outDataSize, void* outData);
static OSStatus CastTap_SetPropertyData(AudioServerPlugInDriverRef inDriver, AudioObjectID inObjectID, pid_t inClientProcessID, const AudioObjectPropertyAddress* inAddress, UInt32 inQualifierDataSize, const void* inQualifierData, UInt32 inDataSize, const void* inData);
static OSStatus CastTap_StartIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus CastTap_StopIO(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID);
static OSStatus CastTap_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, Float64* outSampleTime, UInt64* outHostTime, UInt64* outSeed);
static OSStatus CastTap_WillDoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, Boolean* outWillDo, Boolean* outWillDoInPlace);
static OSStatus CastTap_BeginIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);
static OSStatus CastTap_DoIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, AudioObjectID inStreamObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo, void* ioMainBuffer, void* ioSecondaryBuffer);
static OSStatus CastTap_EndIOOperation(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt32 inClientID, UInt32 inOperationID, UInt32 inIOBufferFrameSize, const AudioServerPlugInIOCycleInfo* inIOCycleInfo);

static AudioServerPlugInDriverInterface gAudioServerPlugInDriverInterface = {
    NULL,
    CastTap_QueryInterface,
    CastTap_AddRef,
    CastTap_Release,
    CastTap_Initialize,
    CastTap_CreateDevice,
    CastTap_DestroyDevice,
    CastTap_AddDeviceClient,
    CastTap_RemoveDeviceClient,
    CastTap_PerformDeviceConfigurationChange,
    CastTap_AbortDeviceConfigurationChange,
    CastTap_HasProperty,
    CastTap_IsPropertySettable,
    CastTap_GetPropertyDataSize,
    CastTap_GetPropertyData,
    CastTap_SetPropertyData,
    CastTap_StartIO,
    CastTap_StopIO,
    CastTap_GetZeroTimeStamp,
    CastTap_WillDoIOOperation,
    CastTap_BeginIOOperation,
    CastTap_DoIOOperation,
    CastTap_EndIOOperation
};

static AudioServerPlugInDriverInterface* gAudioServerPlugInDriverInterfacePtr = &gAudioServerPlugInDriverInterface;
static AudioServerPlugInDriverRef        gAudioServerPlugInDriverRef = &gAudioServerPlugInDriverInterfacePtr;

//==================================================================================================
// Factory Entry Point
//==================================================================================================

__attribute__((visibility("default")))
void* CastTap_Create(CFAllocatorRef inAllocator, CFUUIDRef inRequestedTypeUUID) {
    (void)inAllocator;
    if (CFEqual(inRequestedTypeUUID, kAudioServerPlugInTypeUUID)) {
        return gAudioServerPlugInDriverRef;
    }
    return NULL;
}

//==================================================================================================
// COM Interface Lifecycle
//==================================================================================================

static HRESULT CastTap_QueryInterface(void* inDriver, REFIID inUUID, LPVOID* outInterface) {
    if (inDriver != gAudioServerPlugInDriverRef || outInterface == NULL) {
        return kAudioHardwareBadObjectError;
    }
    CFUUIDRef requestedUUID = CFUUIDCreateFromUUIDBytes(NULL, inUUID);
    if (requestedUUID == NULL) {
        return E_NOINTERFACE;
    }
    Boolean matched = CFEqual(requestedUUID, IUnknownUUID) ||
                      CFEqual(requestedUUID, kAudioServerPlugInDriverInterfaceUUID);
    CFRelease(requestedUUID);
    if (matched) {
        pthread_mutex_lock(&gStateMutex);
        gPlugIn_RefCount += 1;
        pthread_mutex_unlock(&gStateMutex);
        *outInterface = gAudioServerPlugInDriverRef;
        return S_OK;
    }
    *outInterface = NULL;
    return E_NOINTERFACE;
}

static ULONG CastTap_AddRef(void* inDriver) {
    if (inDriver != gAudioServerPlugInDriverRef) {
        return 0;
    }
    pthread_mutex_lock(&gStateMutex);
    ULONG count = ++gPlugIn_RefCount;
    pthread_mutex_unlock(&gStateMutex);
    return count;
}

static ULONG CastTap_Release(void* inDriver) {
    if (inDriver != gAudioServerPlugInDriverRef) {
        return 0;
    }
    pthread_mutex_lock(&gStateMutex);
    ULONG count = (gPlugIn_RefCount > 0) ? --gPlugIn_RefCount : 0;
    pthread_mutex_unlock(&gStateMutex);
    return count;
}

//==================================================================================================
// Initialize
//==================================================================================================

static OSStatus CastTap_Initialize(AudioServerPlugInDriverRef inDriver, AudioServerPlugInHostRef inHost) {
    if (inDriver != gAudioServerPlugInDriverRef || inHost == NULL) {
        return kAudioHardwareBadObjectError;
    }

    pthread_mutex_lock(&gStateMutex);

    gPlugIn_Host = inHost;

    struct mach_timebase_info timeBaseInfo;
    mach_timebase_info(&timeBaseInfo);
    Float64 hostClockFrequency = ((Float64)timeBaseInfo.denom / (Float64)timeBaseInfo.numer) * 1000000000.0;
    gHostTicksPerFrame = hostClockFrequency / kSampleRate;

    for (int i = 0; i < kMaxVirtualDevices; ++i) {
        atomic_store_explicit(&gSlots[i].active, false, memory_order_relaxed);
    }

    if (gCurrentConfigString == NULL) {
        gCurrentConfigString = CFSTR("");
        CFRetain(gCurrentConfigString);
    }

    // Restore persisted virtual speakers from coreaudiod plugin storage
    CFPropertyListRef storedData = NULL;
    OSStatus err = gPlugIn_Host->CopyFromStorage(gPlugIn_Host, kStorageKeyDeviceConfig, &storedData);
    if (err == kAudioHardwareNoError && storedData != NULL) {
        if (CFGetTypeID(storedData) == CFStringGetTypeID()) {
            bool listChanged = false;
            AudioObjectID renamedIDs[kMaxVirtualDevices * 2];
            int renamedCount = 0;
            ApplyConfigLocked((CFStringRef)storedData, &listChanged, renamedIDs, &renamedCount);
        }
        CFRelease(storedData);
    }

    // Restore persisted A/V latency compensation (ms)
    CFPropertyListRef storedLatency = NULL;
    if (gPlugIn_Host->CopyFromStorage(gPlugIn_Host, kStorageKeyLatencyMs, &storedLatency) == kAudioHardwareNoError &&
        storedLatency != NULL) {
        if (CFGetTypeID(storedLatency) == CFStringGetTypeID()) {
            gLatencyMs = ParseLatencyMs((CFStringRef)storedLatency);
        }
        CFRelease(storedLatency);
    }

    pthread_mutex_unlock(&gStateMutex);
    return kAudioHardwareNoError;
}

static OSStatus CastTap_CreateDevice(AudioServerPlugInDriverRef inDriver, CFDictionaryRef inDescription, const AudioServerPlugInClientInfo* inClientInfo, AudioObjectID* outDeviceObjectID) {
    (void)inDriver; (void)inDescription; (void)inClientInfo; (void)outDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus CastTap_DestroyDevice(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID) {
    (void)inDriver; (void)inDeviceObjectID;
    return kAudioHardwareUnsupportedOperationError;
}

static OSStatus CastTap_AddDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientInfo;
    return kAudioHardwareNoError;
}

static OSStatus CastTap_RemoveDeviceClient(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, const AudioServerPlugInClientInfo* inClientInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientInfo;
    return kAudioHardwareNoError;
}

static OSStatus CastTap_PerformDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inChangeAction; (void)inChangeInfo;
    return kAudioHardwareNoError;
}

static OSStatus CastTap_AbortDeviceConfigurationChange(AudioServerPlugInDriverRef inDriver, AudioObjectID inDeviceObjectID, UInt64 inChangeAction, void* inChangeInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inChangeAction; (void)inChangeInfo;
    return kAudioHardwareNoError;
}

//==================================================================================================
// Property Operations: Plugin Object
//==================================================================================================

static Boolean PlugIn_HasProperty(const AudioObjectPropertyAddress* inAddress) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioObjectPropertyCustomPropertyInfoList:
        case kAudioPlugInPropertyDeviceList:
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyTranslateUIDToBox:
        case kAudioPlugInPropertyClockDeviceList:
        case kAudioPlugInPropertyResourceBundle:
        case kCastTapPropertyDeviceConfig:
        case kCastTapPropertyDriverVersion:
        case kCastTapPropertyLatencyMs:
            return true;
        default:
            return false;
    }
}

static OSStatus PlugIn_IsPropertySettable(const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable) {
    switch (inAddress->mSelector) {
        case kCastTapPropertyDeviceConfig:
        case kCastTapPropertyLatencyMs:
            *outIsSettable = true;
            return kAudioHardwareNoError;
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyManufacturer:
        case kAudioObjectPropertyOwnedObjects:
        case kAudioObjectPropertyCustomPropertyInfoList:
        case kAudioPlugInPropertyDeviceList:
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyTranslateUIDToBox:
        case kAudioPlugInPropertyClockDeviceList:
        case kAudioPlugInPropertyResourceBundle:
        case kCastTapPropertyDriverVersion:
            *outIsSettable = false;
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static UInt32 CountActiveDevicesLocked(void) {
    UInt32 count = 0;
    for (int i = 0; i < kMaxVirtualDevices; ++i) {
        if (atomic_load_explicit(&gSlots[i].active, memory_order_relaxed)) {
            count += 2; // 1 visible output device + 1 hidden capture device
        }
    }
    return count;
}

static OSStatus PlugIn_GetPropertyDataSize(const AudioObjectPropertyAddress* inAddress, UInt32* outDataSize) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyManufacturer:
        case kAudioPlugInPropertyResourceBundle:
        case kCastTapPropertyDeviceConfig:
        case kCastTapPropertyDriverVersion:
        case kCastTapPropertyLatencyMs:
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyCustomPropertyInfoList:
            *outDataSize = (UInt32)sizeof(kPlugInCustomProperties);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList: {
            pthread_mutex_lock(&gStateMutex);
            UInt32 count = CountActiveDevicesLocked();
            pthread_mutex_unlock(&gStateMutex);
            *outDataSize = count * sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }
        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyClockDeviceList:
            *outDataSize = 0;
            return kAudioHardwareNoError;
        case kAudioPlugInPropertyTranslateUIDToDevice:
        case kAudioPlugInPropertyTranslateUIDToBox:
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus PlugIn_GetPropertyData(const AudioObjectPropertyAddress* inAddress,
                                       UInt32 inQualifierDataSize,
                                       const void* inQualifierData,
                                       UInt32 inDataSize,
                                       UInt32* outDataSize,
                                       void* outData) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *((AudioClassID*)outData) = kAudioObjectClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *((AudioClassID*)outData) = kAudioPlugInClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyOwner:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *((AudioObjectID*)outData) = kAudioObjectUnknown;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyManufacturer:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *((CFStringRef*)outData) = CFSTR("CastTap");
            CFRetain(*((CFStringRef*)outData));
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kAudioPlugInPropertyResourceBundle:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *((CFStringRef*)outData) = CFSTR("");
            CFRetain(*((CFStringRef*)outData));
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyCustomPropertyInfoList: {
            UInt32 totalBytes = (UInt32)sizeof(kPlugInCustomProperties);
            UInt32 toCopy = (inDataSize < totalBytes) ? inDataSize : totalBytes;
            UInt32 itemCount = toCopy / sizeof(AudioServerPlugInCustomPropertyInfo);
            UInt32 copyBytes = itemCount * sizeof(AudioServerPlugInCustomPropertyInfo);
            if (copyBytes > 0) {
                memcpy(outData, kPlugInCustomProperties, copyBytes);
            }
            *outDataSize = copyBytes;
            return kAudioHardwareNoError;
        }

        case kAudioPlugInPropertyBoxList:
        case kAudioPlugInPropertyClockDeviceList:
            *outDataSize = 0;
            return kAudioHardwareNoError;

        case kAudioPlugInPropertyTranslateUIDToBox:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *((AudioObjectID*)outData) = kAudioObjectUnknown;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;

        case kCastTapPropertyDriverVersion:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *((CFStringRef*)outData) = CFSTR(kDriver_VersionString);
            CFRetain(*((CFStringRef*)outData));
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kCastTapPropertyLatencyMs:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            pthread_mutex_lock(&gStateMutex);
            UInt32 ms = gLatencyMs;
            pthread_mutex_unlock(&gStateMutex);
            *((CFStringRef*)outData) = CFStringCreateWithFormat(kCFAllocatorDefault, NULL, CFSTR("%u"), (unsigned)ms);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kCastTapPropertyDeviceConfig:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            pthread_mutex_lock(&gStateMutex);
            *((CFStringRef*)outData) = gCurrentConfigString ? CFStringCreateCopy(kCFAllocatorDefault, gCurrentConfigString) : CFSTR("");
            if (gCurrentConfigString == NULL) {
                CFRetain(*((CFStringRef*)outData));
            }
            pthread_mutex_unlock(&gStateMutex);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyOwnedObjects:
        case kAudioPlugInPropertyDeviceList: {
            pthread_mutex_lock(&gStateMutex);
            UInt32 maxItems = inDataSize / sizeof(AudioObjectID);
            AudioObjectID* list = (AudioObjectID*)outData;
            UInt32 written = 0;
            for (int i = 0; i < kMaxVirtualDevices; ++i) {
                if (atomic_load_explicit(&gSlots[i].active, memory_order_relaxed)) {
                    if (written < maxItems) {
                        list[written++] = gSlots[i].baseObjectID + kSlotOffset_OutputDevice;
                    }
                    if (written < maxItems) {
                        list[written++] = gSlots[i].baseObjectID + kSlotOffset_CaptureDevice;
                    }
                }
            }
            pthread_mutex_unlock(&gStateMutex);
            *outDataSize = written * sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }

        case kAudioPlugInPropertyTranslateUIDToDevice: {
            if (inQualifierDataSize < sizeof(CFStringRef) || inQualifierData == NULL) {
                return kAudioHardwareBadPropertySizeError;
            }
            if (inDataSize < sizeof(AudioObjectID)) {
                return kAudioHardwareBadPropertySizeError;
            }
            CFStringRef targetUID = *((const CFStringRef*)inQualifierData);
            AudioObjectID foundID = kAudioObjectUnknown;

            if (targetUID != NULL) {
                pthread_mutex_lock(&gStateMutex);
                for (int i = 0; i < kMaxVirtualDevices; ++i) {
                    if (!atomic_load_explicit(&gSlots[i].active, memory_order_relaxed)) {
                        continue;
                    }
                    CFStringRef outUID = CreateOutputUID(&gSlots[i]);
                    if (CFEqual(targetUID, outUID)) {
                        foundID = gSlots[i].baseObjectID + kSlotOffset_OutputDevice;
                        CFRelease(outUID);
                        break;
                    }
                    CFRelease(outUID);

                    CFStringRef capUID = CreateCaptureUID(&gSlots[i]);
                    if (CFEqual(targetUID, capUID)) {
                        foundID = gSlots[i].baseObjectID + kSlotOffset_CaptureDevice;
                        CFRelease(capUID);
                        break;
                    }
                    CFRelease(capUID);
                }
                pthread_mutex_unlock(&gStateMutex);
            }

            *((AudioObjectID*)outData) = foundID;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }

        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus PlugIn_SetPropertyData(const AudioObjectPropertyAddress* inAddress,
                                       UInt32 inDataSize,
                                       const void* inData) {
    if (inAddress->mSelector == kCastTapPropertyLatencyMs) {
        if (inDataSize != sizeof(CFStringRef) || inData == NULL) {
            return kAudioHardwareBadPropertySizeError;
        }
        CFStringRef latStr = *((const CFStringRef*)inData);
        if (latStr != NULL && CFGetTypeID(latStr) != CFStringGetTypeID()) {
            return kAudioHardwareBadPropertySizeError;
        }
        UInt32 newMs = ParseLatencyMs(latStr);
        AudioObjectID outputIDs[kMaxVirtualDevices];
        int outputCount = 0;

        pthread_mutex_lock(&gStateMutex);
        bool changed = (gLatencyMs != newMs);
        gLatencyMs = newMs;
        for (int i = 0; i < kMaxVirtualDevices; ++i) {
            if (atomic_load_explicit(&gSlots[i].active, memory_order_relaxed)) {
                outputIDs[outputCount++] = gSlots[i].baseObjectID + kSlotOffset_OutputDevice;
            }
        }
        pthread_mutex_unlock(&gStateMutex);

        if (gPlugIn_Host != NULL) {
            CFStringRef saveStr = CFStringCreateWithFormat(kCFAllocatorDefault, NULL, CFSTR("%u"), (unsigned)newMs);
            if (saveStr != NULL) {
                gPlugIn_Host->WriteToStorage(gPlugIn_Host, kStorageKeyLatencyMs, saveStr);
                CFRelease(saveStr);
            }
        }

        if (changed) {
            for (int i = 0; i < outputCount; ++i) {
                AudioObjectPropertyAddress addrs[2] = {
                    { kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain },
                    { kAudioDevicePropertyLatency, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain }
                };
                NotifyPropertiesChangedAsync(outputIDs[i], 2, addrs);
            }
        }
        return kAudioHardwareNoError;
    }

    if (inAddress->mSelector != kCastTapPropertyDeviceConfig) {
        return kAudioHardwareUnknownPropertyError;
    }
    if (inDataSize != sizeof(CFStringRef) || inData == NULL) {
        return kAudioHardwareBadPropertySizeError;
    }
    CFStringRef newConfig = *((const CFStringRef*)inData);
    if (newConfig != NULL && CFGetTypeID(newConfig) != CFStringGetTypeID()) {
        return kAudioHardwareBadPropertySizeError;
    }

    bool listChanged = false;
    AudioObjectID renamedIDs[kMaxVirtualDevices * 2];
    int renamedCount = 0;

    pthread_mutex_lock(&gStateMutex);
    ApplyConfigLocked(newConfig, &listChanged, renamedIDs, &renamedCount);
    CFStringRef configToSave = gCurrentConfigString ? CFStringCreateCopy(kCFAllocatorDefault, gCurrentConfigString) : NULL;
    pthread_mutex_unlock(&gStateMutex);

    if (configToSave != NULL && gPlugIn_Host != NULL) {
        gPlugIn_Host->WriteToStorage(gPlugIn_Host, kStorageKeyDeviceConfig, configToSave);
        CFRelease(configToSave);
    }

    if (listChanged) {
        AudioObjectPropertyAddress addrs[2] = {
            { kAudioObjectPropertyOwnedObjects, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
            { kAudioPlugInPropertyDeviceList,   kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain }
        };
        NotifyPropertiesChangedAsync(kAudioObjectPlugInObject, 2, addrs);
    }

    for (int i = 0; i < renamedCount; ++i) {
        AudioObjectPropertyAddress nameAddr = {
            kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
        };
        NotifyPropertiesChangedAsync(renamedIDs[i], 1, &nameAddr);
    }

    return kAudioHardwareNoError;
}

//==================================================================================================
// Property Operations: Device Objects (Visible Output & Hidden Capture)
//==================================================================================================

static Boolean Device_HasProperty(bool isCapture, const AudioObjectPropertyAddress* inAddress) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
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
        case kAudioDevicePropertyClockAlgorithm:
        case kAudioDevicePropertyClockIsStable:
            return true;
        case kAudioDevicePropertyPreferredChannelsForStereo:
        case kAudioDevicePropertyPreferredChannelLayout:
            if (isCapture) {
                return (inAddress->mScope == kAudioObjectPropertyScopeInput);
            } else {
                return (inAddress->mScope == kAudioObjectPropertyScopeOutput);
            }
        default:
            return false;
    }
}

static OSStatus Device_IsPropertySettable(bool isCapture, const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable) {
    switch (inAddress->mSelector) {
        case kAudioDevicePropertyNominalSampleRate:
            *outIsSettable = true;
            return kAudioHardwareNoError;
        default:
            if (Device_HasProperty(isCapture, inAddress)) {
                *outIsSettable = false;
                return kAudioHardwareNoError;
            }
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Device_GetPropertyDataSize(bool isCapture,
                                           const AudioObjectPropertyAddress* inAddress,
                                           UInt32* outDataSize) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyName:
        case kAudioObjectPropertyManufacturer:
        case kAudioDevicePropertyDeviceUID:
        case kAudioDevicePropertyModelUID:
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwnedObjects:
            if (isCapture) {
                bool includeIn = (inAddress->mScope == kAudioObjectPropertyScopeGlobal ||
                                  inAddress->mScope == kAudioObjectPropertyScopeInput);
                *outDataSize = includeIn ? sizeof(AudioObjectID) : 0;
            } else {
                bool includeOut = (inAddress->mScope == kAudioObjectPropertyScopeGlobal ||
                                   inAddress->mScope == kAudioObjectPropertyScopeOutput);
                *outDataSize = includeOut ? (3 * sizeof(AudioObjectID)) : 0;
            }
            return kAudioHardwareNoError;
        case kAudioDevicePropertyStreams:
            if (isCapture) {
                bool includeIn = (inAddress->mScope == kAudioObjectPropertyScopeGlobal ||
                                  inAddress->mScope == kAudioObjectPropertyScopeInput);
                *outDataSize = includeIn ? sizeof(AudioObjectID) : 0;
            } else {
                bool includeOut = (inAddress->mScope == kAudioObjectPropertyScopeGlobal ||
                                   inAddress->mScope == kAudioObjectPropertyScopeOutput);
                *outDataSize = includeOut ? sizeof(AudioObjectID) : 0;
            }
            return kAudioHardwareNoError;
        case kAudioObjectPropertyControlList:
            if (isCapture) {
                *outDataSize = 0;
            } else {
                bool includeOut = (inAddress->mScope == kAudioObjectPropertyScopeGlobal ||
                                   inAddress->mScope == kAudioObjectPropertyScopeOutput);
                *outDataSize = includeOut ? (2 * sizeof(AudioObjectID)) : 0;
            }
            return kAudioHardwareNoError;
        case kAudioDevicePropertyRelatedDevices:
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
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
        case kAudioDevicePropertyClockAlgorithm:
        case kAudioDevicePropertyClockIsStable:
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyNominalSampleRate:
            *outDataSize = sizeof(Float64);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyAvailableNominalSampleRates:
            *outDataSize = sizeof(AudioValueRange);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyPreferredChannelsForStereo:
            *outDataSize = 2 * sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioDevicePropertyPreferredChannelLayout:
            *outDataSize = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) +
                                    kChannelCount * sizeof(AudioChannelDescription));
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Device_GetPropertyData(VirtualDeviceSlot* slot,
                                       bool isCapture,
                                       const AudioObjectPropertyAddress* inAddress,
                                       UInt32 inDataSize,
                                       UInt32* outDataSize,
                                       void* outData) {
    AudioObjectID selfID = slot->baseObjectID + (isCapture ? kSlotOffset_CaptureDevice : kSlotOffset_OutputDevice);

    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *((AudioClassID*)outData) = kAudioObjectClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *((AudioClassID*)outData) = kAudioDeviceClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyOwner:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *((AudioObjectID*)outData) = kAudioObjectPlugInObject;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyName:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            pthread_mutex_lock(&gStateMutex);
            if (isCapture) {
                *((CFStringRef*)outData) = CreateCaptureName(slot);
            } else {
                *((CFStringRef*)outData) = CFStringCreateWithCString(kCFAllocatorDefault, slot->displayName, kCFStringEncodingUTF8);
            }
            pthread_mutex_unlock(&gStateMutex);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyManufacturer:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *((CFStringRef*)outData) = CFSTR("CastTap");
            CFRetain(*((CFStringRef*)outData));
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyDeviceUID:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            pthread_mutex_lock(&gStateMutex);
            *((CFStringRef*)outData) = isCapture ? CreateCaptureUID(slot) : CreateOutputUID(slot);
            pthread_mutex_unlock(&gStateMutex);
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyModelUID:
            if (inDataSize < sizeof(CFStringRef)) return kAudioHardwareBadPropertySizeError;
            *((CFStringRef*)outData) = isCapture ? CFSTR("com.casttap.model.capture") : CFSTR("com.casttap.model.output");
            CFRetain(*((CFStringRef*)outData));
            *outDataSize = sizeof(CFStringRef);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyOwnedObjects: {
            UInt32 maxItems = inDataSize / sizeof(AudioObjectID);
            AudioObjectID* list = (AudioObjectID*)outData;
            UInt32 n = 0;
            if (isCapture) {
                if ((inAddress->mScope == kAudioObjectPropertyScopeGlobal ||
                     inAddress->mScope == kAudioObjectPropertyScopeInput) && maxItems >= 1) {
                    list[n++] = slot->baseObjectID + kSlotOffset_CaptureStream;
                }
            } else {
                if (inAddress->mScope == kAudioObjectPropertyScopeGlobal ||
                    inAddress->mScope == kAudioObjectPropertyScopeOutput) {
                    if (n < maxItems) list[n++] = slot->baseObjectID + kSlotOffset_OutputStream;
                    if (n < maxItems) list[n++] = slot->baseObjectID + kSlotOffset_VolumeControl;
                    if (n < maxItems) list[n++] = slot->baseObjectID + kSlotOffset_MuteControl;
                }
            }
            *outDataSize = n * sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }

        case kAudioDevicePropertyStreams: {
            UInt32 maxItems = inDataSize / sizeof(AudioObjectID);
            AudioObjectID* list = (AudioObjectID*)outData;
            UInt32 n = 0;
            if (isCapture) {
                if ((inAddress->mScope == kAudioObjectPropertyScopeGlobal ||
                     inAddress->mScope == kAudioObjectPropertyScopeInput) && maxItems >= 1) {
                    list[n++] = slot->baseObjectID + kSlotOffset_CaptureStream;
                }
            } else {
                if ((inAddress->mScope == kAudioObjectPropertyScopeGlobal ||
                     inAddress->mScope == kAudioObjectPropertyScopeOutput) && maxItems >= 1) {
                    list[n++] = slot->baseObjectID + kSlotOffset_OutputStream;
                }
            }
            *outDataSize = n * sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }

        case kAudioObjectPropertyControlList: {
            UInt32 maxItems = inDataSize / sizeof(AudioObjectID);
            AudioObjectID* list = (AudioObjectID*)outData;
            UInt32 n = 0;
            if (!isCapture &&
                (inAddress->mScope == kAudioObjectPropertyScopeGlobal ||
                 inAddress->mScope == kAudioObjectPropertyScopeOutput)) {
                if (n < maxItems) list[n++] = slot->baseObjectID + kSlotOffset_VolumeControl;
                if (n < maxItems) list[n++] = slot->baseObjectID + kSlotOffset_MuteControl;
            }
            *outDataSize = n * sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        }

        case kAudioDevicePropertyRelatedDevices:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *((AudioObjectID*)outData) = selfID;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyTransportType:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = kAudioDeviceTransportTypeVirtual;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyClockDomain:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyDeviceIsAlive:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = 1;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyDeviceIsRunning:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            pthread_mutex_lock(&gStateMutex);
            *((UInt32*)outData) = isCapture ? (slot->captureIOClients > 0 ? 1 : 0)
                                            : (slot->outputIOClients > 0 ? 1 : 0);
            pthread_mutex_unlock(&gStateMutex);
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyDeviceCanBeDefaultDevice:
        case kAudioDevicePropertyDeviceCanBeDefaultSystemDevice:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            if (isCapture) {
                *((UInt32*)outData) = 0;
            } else {
                *((UInt32*)outData) = (inAddress->mScope == kAudioObjectPropertyScopeOutput ||
                                       inAddress->mScope == kAudioObjectPropertyScopeGlobal) ? 1 : 0;
            }
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyLatency: {
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            if (!isCapture &&
                (inAddress->mScope == kAudioObjectPropertyScopeOutput ||
                 inAddress->mScope == kAudioObjectPropertyScopeGlobal)) {
                pthread_mutex_lock(&gStateMutex);
                UInt32 ms = gLatencyMs;
                pthread_mutex_unlock(&gStateMutex);
                *((UInt32*)outData) = (UInt32)(((uint64_t)ms * (uint64_t)kSampleRate) / 1000ULL);
            } else {
                *((UInt32*)outData) = 0;
            }
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        }

        case kAudioDevicePropertySafetyOffset:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyNominalSampleRate:
            if (inDataSize < sizeof(Float64)) return kAudioHardwareBadPropertySizeError;
            *((Float64*)outData) = kSampleRate;
            *outDataSize = sizeof(Float64);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyAvailableNominalSampleRates: {
            if (inDataSize < sizeof(AudioValueRange)) return kAudioHardwareBadPropertySizeError;
            AudioValueRange* range = (AudioValueRange*)outData;
            range->mMinimum = kSampleRate;
            range->mMaximum = kSampleRate;
            *outDataSize = sizeof(AudioValueRange);
            return kAudioHardwareNoError;
        }

        case kAudioDevicePropertyIsHidden:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = isCapture ? 1 : 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyPreferredChannelsForStereo: {
            if (inDataSize < 2 * sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            UInt32* ch = (UInt32*)outData;
            ch[0] = 1;
            ch[1] = 2;
            *outDataSize = 2 * sizeof(UInt32);
            return kAudioHardwareNoError;
        }

        case kAudioDevicePropertyPreferredChannelLayout: {
            UInt32 needed = (UInt32)(offsetof(AudioChannelLayout, mChannelDescriptions) +
                                     kChannelCount * sizeof(AudioChannelDescription));
            if (inDataSize < needed) return kAudioHardwareBadPropertySizeError;
            AudioChannelLayout* layout = (AudioChannelLayout*)outData;
            memset(layout, 0, needed);
            layout->mChannelLayoutTag = kAudioChannelLayoutTag_UseChannelDescriptions;
            layout->mNumberChannelDescriptions = kChannelCount;
            layout->mChannelDescriptions[0].mChannelLabel = kAudioChannelLabel_Left;
            layout->mChannelDescriptions[1].mChannelLabel = kAudioChannelLabel_Right;
            *outDataSize = needed;
            return kAudioHardwareNoError;
        }

        case kAudioDevicePropertyZeroTimeStampPeriod:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = kZeroTimeStampPeriod;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyClockAlgorithm:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = kAudioDeviceClockAlgorithmRaw;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioDevicePropertyClockIsStable:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = 1;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Device_SetPropertyData(const AudioObjectPropertyAddress* inAddress,
                                       UInt32 inDataSize,
                                       const void* inData) {
    if (inAddress->mSelector == kAudioDevicePropertyNominalSampleRate) {
        if (inDataSize != sizeof(Float64) || inData == NULL) {
            return kAudioHardwareBadPropertySizeError;
        }
        Float64 rate = *((const Float64*)inData);
        if (fabs(rate - kSampleRate) > 1.0) {
            return kAudioDeviceUnsupportedFormatError;
        }
        return kAudioHardwareNoError;
    }
    return kAudioHardwareUnknownPropertyError;
}

//==================================================================================================
// Property Operations: Stream Objects
//==================================================================================================

static Boolean Stream_HasProperty(const AudioObjectPropertyAddress* inAddress) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency:
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyPhysicalFormat:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            return true;
        default:
            return false;
    }
}

static OSStatus Stream_IsPropertySettable(const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable) {
    switch (inAddress->mSelector) {
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            *outIsSettable = true;
            return kAudioHardwareNoError;
        default:
            if (Stream_HasProperty(inAddress)) {
                *outIsSettable = false;
                return kAudioHardwareNoError;
            }
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Stream_GetPropertyDataSize(const AudioObjectPropertyAddress* inAddress, UInt32* outDataSize) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyIsActive:
        case kAudioStreamPropertyDirection:
        case kAudioStreamPropertyTerminalType:
        case kAudioStreamPropertyStartingChannel:
        case kAudioStreamPropertyLatency:
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            *outDataSize = sizeof(AudioStreamBasicDescription);
            return kAudioHardwareNoError;
        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats:
            *outDataSize = sizeof(AudioStreamRangedDescription);
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Stream_GetPropertyData(VirtualDeviceSlot* slot,
                                       bool isCapture,
                                       const AudioObjectPropertyAddress* inAddress,
                                       UInt32 inDataSize,
                                       UInt32* outDataSize,
                                       void* outData) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *((AudioClassID*)outData) = kAudioObjectClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *((AudioClassID*)outData) = kAudioStreamClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyOwner:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *((AudioObjectID*)outData) = slot->baseObjectID + (isCapture ? kSlotOffset_CaptureDevice : kSlotOffset_OutputDevice);
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;

        case kAudioStreamPropertyIsActive:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = 1;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioStreamPropertyDirection:
            // CoreAudio: 0 = Output, 1 = Input
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = isCapture ? 1 : 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioStreamPropertyTerminalType:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = isCapture ? kAudioStreamTerminalTypeLine : kAudioStreamTerminalTypeSpeaker;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioStreamPropertyStartingChannel:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = 1;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioStreamPropertyLatency:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            *((UInt32*)outData) = 0;
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        case kAudioStreamPropertyVirtualFormat:
        case kAudioStreamPropertyPhysicalFormat:
            if (inDataSize < sizeof(AudioStreamBasicDescription)) return kAudioHardwareBadPropertySizeError;
            FillStreamBasicDescription((AudioStreamBasicDescription*)outData);
            *outDataSize = sizeof(AudioStreamBasicDescription);
            return kAudioHardwareNoError;

        case kAudioStreamPropertyAvailableVirtualFormats:
        case kAudioStreamPropertyAvailablePhysicalFormats: {
            if (inDataSize < sizeof(AudioStreamRangedDescription)) return kAudioHardwareBadPropertySizeError;
            AudioStreamRangedDescription* ranged = (AudioStreamRangedDescription*)outData;
            FillStreamBasicDescription(&ranged->mFormat);
            ranged->mSampleRateRange.mMinimum = kSampleRate;
            ranged->mSampleRateRange.mMaximum = kSampleRate;
            *outDataSize = sizeof(AudioStreamRangedDescription);
            return kAudioHardwareNoError;
        }

        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus Stream_SetPropertyData(const AudioObjectPropertyAddress* inAddress,
                                       UInt32 inDataSize,
                                       const void* inData) {
    if (inAddress->mSelector == kAudioStreamPropertyVirtualFormat ||
        inAddress->mSelector == kAudioStreamPropertyPhysicalFormat) {
        if (inDataSize != sizeof(AudioStreamBasicDescription) || inData == NULL) {
            return kAudioHardwareBadPropertySizeError;
        }
        const AudioStreamBasicDescription* desc = (const AudioStreamBasicDescription*)inData;
        if (desc->mFormatID != kAudioFormatLinearPCM ||
            desc->mChannelsPerFrame != kChannelCount ||
            fabs(desc->mSampleRate - kSampleRate) > 1.0) {
            return kAudioDeviceUnsupportedFormatError;
        }
        return kAudioHardwareNoError;
    }
    return kAudioHardwareUnknownPropertyError;
}

//==================================================================================================
// Property Operations: Volume & Mute Control Objects
//==================================================================================================

static Boolean VolumeControl_HasProperty(const AudioObjectPropertyAddress* inAddress) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioControlPropertyScope:
        case kAudioControlPropertyElement:
        case kAudioLevelControlPropertyScalarValue:
        case kAudioLevelControlPropertyDecibelValue:
        case kAudioLevelControlPropertyDecibelRange:
        case kAudioLevelControlPropertyConvertScalarToDecibels:
        case kAudioLevelControlPropertyConvertDecibelsToScalar:
            return true;
        default:
            return false;
    }
}

static OSStatus VolumeControl_IsPropertySettable(const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable) {
    switch (inAddress->mSelector) {
        case kAudioLevelControlPropertyScalarValue:
        case kAudioLevelControlPropertyDecibelValue:
            *outIsSettable = true;
            return kAudioHardwareNoError;
        default:
            if (VolumeControl_HasProperty(inAddress)) {
                *outIsSettable = false;
                return kAudioHardwareNoError;
            }
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus VolumeControl_GetPropertyDataSize(const AudioObjectPropertyAddress* inAddress, UInt32* outDataSize) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioControlPropertyScope:
            *outDataSize = sizeof(AudioObjectPropertyScope);
            return kAudioHardwareNoError;
        case kAudioControlPropertyElement:
            *outDataSize = sizeof(AudioObjectPropertyElement);
            return kAudioHardwareNoError;
        case kAudioLevelControlPropertyScalarValue:
        case kAudioLevelControlPropertyDecibelValue:
        case kAudioLevelControlPropertyConvertScalarToDecibels:
        case kAudioLevelControlPropertyConvertDecibelsToScalar:
            *outDataSize = sizeof(Float32);
            return kAudioHardwareNoError;
        case kAudioLevelControlPropertyDecibelRange:
            *outDataSize = sizeof(AudioValueRange);
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus VolumeControl_GetPropertyData(VirtualDeviceSlot* slot,
                                              const AudioObjectPropertyAddress* inAddress,
                                              UInt32 inDataSize,
                                              UInt32* outDataSize,
                                              void* outData) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *((AudioClassID*)outData) = kAudioLevelControlClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *((AudioClassID*)outData) = kAudioVolumeControlClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyOwner:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *((AudioObjectID*)outData) = slot->baseObjectID + kSlotOffset_OutputDevice;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;

        case kAudioControlPropertyScope:
            if (inDataSize < sizeof(AudioObjectPropertyScope)) return kAudioHardwareBadPropertySizeError;
            *((AudioObjectPropertyScope*)outData) = kAudioObjectPropertyScopeOutput;
            *outDataSize = sizeof(AudioObjectPropertyScope);
            return kAudioHardwareNoError;

        case kAudioControlPropertyElement:
            if (inDataSize < sizeof(AudioObjectPropertyElement)) return kAudioHardwareBadPropertySizeError;
            *((AudioObjectPropertyElement*)outData) = kAudioObjectPropertyElementMain;
            *outDataSize = sizeof(AudioObjectPropertyElement);
            return kAudioHardwareNoError;

        case kAudioLevelControlPropertyScalarValue:
            if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
            pthread_mutex_lock(&gStateMutex);
            *((Float32*)outData) = slot->volumeScalar;
            pthread_mutex_unlock(&gStateMutex);
            *outDataSize = sizeof(Float32);
            return kAudioHardwareNoError;

        case kAudioLevelControlPropertyDecibelValue:
            if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
            pthread_mutex_lock(&gStateMutex);
            *((Float32*)outData) = ScalarToDecibels(slot->volumeScalar);
            pthread_mutex_unlock(&gStateMutex);
            *outDataSize = sizeof(Float32);
            return kAudioHardwareNoError;

        case kAudioLevelControlPropertyDecibelRange: {
            if (inDataSize < sizeof(AudioValueRange)) return kAudioHardwareBadPropertySizeError;
            AudioValueRange* range = (AudioValueRange*)outData;
            range->mMinimum = kVolumeMinDB;
            range->mMaximum = kVolumeMaxDB;
            *outDataSize = sizeof(AudioValueRange);
            return kAudioHardwareNoError;
        }

        case kAudioLevelControlPropertyConvertScalarToDecibels: {
            if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
            Float32 scalar = *((Float32*)outData);
            *((Float32*)outData) = ScalarToDecibels(scalar);
            *outDataSize = sizeof(Float32);
            return kAudioHardwareNoError;
        }

        case kAudioLevelControlPropertyConvertDecibelsToScalar: {
            if (inDataSize < sizeof(Float32)) return kAudioHardwareBadPropertySizeError;
            Float32 db = *((Float32*)outData);
            *((Float32*)outData) = DecibelsToScalar(db);
            *outDataSize = sizeof(Float32);
            return kAudioHardwareNoError;
        }

        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus VolumeControl_SetPropertyData(VirtualDeviceSlot* slot,
                                              const AudioObjectPropertyAddress* inAddress,
                                              UInt32 inDataSize,
                                              const void* inData) {
    if (inDataSize != sizeof(Float32) || inData == NULL) {
        return kAudioHardwareBadPropertySizeError;
    }
    Float32 newScalar = 0.0f;
    if (inAddress->mSelector == kAudioLevelControlPropertyScalarValue) {
        newScalar = *((const Float32*)inData);
    } else if (inAddress->mSelector == kAudioLevelControlPropertyDecibelValue) {
        newScalar = DecibelsToScalar(*((const Float32*)inData));
    } else {
        return kAudioHardwareUnknownPropertyError;
    }

    if (newScalar < 0.0f) newScalar = 0.0f;
    if (newScalar > 1.0f) newScalar = 1.0f;

    bool changed = false;
    pthread_mutex_lock(&gStateMutex);
    if (fabsf(slot->volumeScalar - newScalar) > 0.0001f) {
        slot->volumeScalar = newScalar;
        changed = true;
    }
    AudioObjectID controlID = slot->baseObjectID + kSlotOffset_VolumeControl;
    pthread_mutex_unlock(&gStateMutex);

    if (changed) {
        AudioObjectPropertyAddress addrs[2] = {
            { kAudioLevelControlPropertyScalarValue,  kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain },
            { kAudioLevelControlPropertyDecibelValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain }
        };
        NotifyPropertiesChangedAsync(controlID, 2, addrs);
    }
    return kAudioHardwareNoError;
}

static Boolean MuteControl_HasProperty(const AudioObjectPropertyAddress* inAddress) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
        case kAudioObjectPropertyOwner:
        case kAudioControlPropertyScope:
        case kAudioControlPropertyElement:
        case kAudioBooleanControlPropertyValue:
            return true;
        default:
            return false;
    }
}

static OSStatus MuteControl_IsPropertySettable(const AudioObjectPropertyAddress* inAddress, Boolean* outIsSettable) {
    if (inAddress->mSelector == kAudioBooleanControlPropertyValue) {
        *outIsSettable = true;
        return kAudioHardwareNoError;
    }
    if (MuteControl_HasProperty(inAddress)) {
        *outIsSettable = false;
        return kAudioHardwareNoError;
    }
    return kAudioHardwareUnknownPropertyError;
}

static OSStatus MuteControl_GetPropertyDataSize(const AudioObjectPropertyAddress* inAddress, UInt32* outDataSize) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
        case kAudioObjectPropertyClass:
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;
        case kAudioObjectPropertyOwner:
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;
        case kAudioControlPropertyScope:
            *outDataSize = sizeof(AudioObjectPropertyScope);
            return kAudioHardwareNoError;
        case kAudioControlPropertyElement:
            *outDataSize = sizeof(AudioObjectPropertyElement);
            return kAudioHardwareNoError;
        case kAudioBooleanControlPropertyValue:
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;
        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus MuteControl_GetPropertyData(VirtualDeviceSlot* slot,
                                            const AudioObjectPropertyAddress* inAddress,
                                            UInt32 inDataSize,
                                            UInt32* outDataSize,
                                            void* outData) {
    switch (inAddress->mSelector) {
        case kAudioObjectPropertyBaseClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *((AudioClassID*)outData) = kAudioBooleanControlClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyClass:
            if (inDataSize < sizeof(AudioClassID)) return kAudioHardwareBadPropertySizeError;
            *((AudioClassID*)outData) = kAudioMuteControlClassID;
            *outDataSize = sizeof(AudioClassID);
            return kAudioHardwareNoError;

        case kAudioObjectPropertyOwner:
            if (inDataSize < sizeof(AudioObjectID)) return kAudioHardwareBadPropertySizeError;
            *((AudioObjectID*)outData) = slot->baseObjectID + kSlotOffset_OutputDevice;
            *outDataSize = sizeof(AudioObjectID);
            return kAudioHardwareNoError;

        case kAudioControlPropertyScope:
            if (inDataSize < sizeof(AudioObjectPropertyScope)) return kAudioHardwareBadPropertySizeError;
            *((AudioObjectPropertyScope*)outData) = kAudioObjectPropertyScopeOutput;
            *outDataSize = sizeof(AudioObjectPropertyScope);
            return kAudioHardwareNoError;

        case kAudioControlPropertyElement:
            if (inDataSize < sizeof(AudioObjectPropertyElement)) return kAudioHardwareBadPropertySizeError;
            *((AudioObjectPropertyElement*)outData) = kAudioObjectPropertyElementMain;
            *outDataSize = sizeof(AudioObjectPropertyElement);
            return kAudioHardwareNoError;

        case kAudioBooleanControlPropertyValue:
            if (inDataSize < sizeof(UInt32)) return kAudioHardwareBadPropertySizeError;
            pthread_mutex_lock(&gStateMutex);
            *((UInt32*)outData) = slot->isMuted;
            pthread_mutex_unlock(&gStateMutex);
            *outDataSize = sizeof(UInt32);
            return kAudioHardwareNoError;

        default:
            return kAudioHardwareUnknownPropertyError;
    }
}

static OSStatus MuteControl_SetPropertyData(VirtualDeviceSlot* slot,
                                            const AudioObjectPropertyAddress* inAddress,
                                            UInt32 inDataSize,
                                            const void* inData) {
    if (inAddress->mSelector != kAudioBooleanControlPropertyValue) {
        return kAudioHardwareUnknownPropertyError;
    }
    if (inDataSize != sizeof(UInt32) || inData == NULL) {
        return kAudioHardwareBadPropertySizeError;
    }
    UInt32 newMuted = (*((const UInt32*)inData) != 0) ? 1 : 0;

    bool changed = false;
    pthread_mutex_lock(&gStateMutex);
    if (slot->isMuted != newMuted) {
        slot->isMuted = newMuted;
        changed = true;
    }
    AudioObjectID controlID = slot->baseObjectID + kSlotOffset_MuteControl;
    pthread_mutex_unlock(&gStateMutex);

    if (changed) {
        AudioObjectPropertyAddress addr = {
            kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain
        };
        NotifyPropertiesChangedAsync(controlID, 1, &addr);
    }
    return kAudioHardwareNoError;
}

//==================================================================================================
// Dispatching Property Operations
//==================================================================================================

static Boolean CastTap_HasProperty(AudioServerPlugInDriverRef inDriver,
                                      AudioObjectID inObjectID,
                                      pid_t inClientProcessID,
                                      const AudioObjectPropertyAddress* inAddress) {
    (void)inClientProcessID;
    if (inDriver != gAudioServerPlugInDriverRef || inAddress == NULL) {
        return false;
    }
    if (inObjectID == kAudioObjectPlugInObject) {
        return PlugIn_HasProperty(inAddress);
    }
    int offset = -1;
    VirtualDeviceSlot* slot = FindSlotForObjectID(inObjectID, &offset);
    if (slot == NULL) {
        return false;
    }
    switch (offset) {
        case kSlotOffset_OutputDevice:
            return Device_HasProperty(false, inAddress);
        case kSlotOffset_CaptureDevice:
            return Device_HasProperty(true, inAddress);
        case kSlotOffset_OutputStream:
        case kSlotOffset_CaptureStream:
            return Stream_HasProperty(inAddress);
        case kSlotOffset_VolumeControl:
            return VolumeControl_HasProperty(inAddress);
        case kSlotOffset_MuteControl:
            return MuteControl_HasProperty(inAddress);
        default:
            return false;
    }
}

static OSStatus CastTap_IsPropertySettable(AudioServerPlugInDriverRef inDriver,
                                              AudioObjectID inObjectID,
                                              pid_t inClientProcessID,
                                              const AudioObjectPropertyAddress* inAddress,
                                              Boolean* outIsSettable) {
    (void)inClientProcessID;
    if (inDriver != gAudioServerPlugInDriverRef || inAddress == NULL || outIsSettable == NULL) {
        return kAudioHardwareBadObjectError;
    }
    if (inObjectID == kAudioObjectPlugInObject) {
        return PlugIn_IsPropertySettable(inAddress, outIsSettable);
    }
    int offset = -1;
    VirtualDeviceSlot* slot = FindSlotForObjectID(inObjectID, &offset);
    if (slot == NULL) {
        return kAudioHardwareBadObjectError;
    }
    switch (offset) {
        case kSlotOffset_OutputDevice:
            return Device_IsPropertySettable(false, inAddress, outIsSettable);
        case kSlotOffset_CaptureDevice:
            return Device_IsPropertySettable(true, inAddress, outIsSettable);
        case kSlotOffset_OutputStream:
        case kSlotOffset_CaptureStream:
            return Stream_IsPropertySettable(inAddress, outIsSettable);
        case kSlotOffset_VolumeControl:
            return VolumeControl_IsPropertySettable(inAddress, outIsSettable);
        case kSlotOffset_MuteControl:
            return MuteControl_IsPropertySettable(inAddress, outIsSettable);
        default:
            return kAudioHardwareBadObjectError;
    }
}

static OSStatus CastTap_GetPropertyDataSize(AudioServerPlugInDriverRef inDriver,
                                               AudioObjectID inObjectID,
                                               pid_t inClientProcessID,
                                               const AudioObjectPropertyAddress* inAddress,
                                               UInt32 inQualifierDataSize,
                                               const void* inQualifierData,
                                               UInt32* outDataSize) {
    (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (inDriver != gAudioServerPlugInDriverRef || inAddress == NULL || outDataSize == NULL) {
        return kAudioHardwareBadObjectError;
    }
    if (inObjectID == kAudioObjectPlugInObject) {
        return PlugIn_GetPropertyDataSize(inAddress, outDataSize);
    }
    int offset = -1;
    VirtualDeviceSlot* slot = FindSlotForObjectID(inObjectID, &offset);
    if (slot == NULL) {
        return kAudioHardwareBadObjectError;
    }
    switch (offset) {
        case kSlotOffset_OutputDevice:
            return Device_GetPropertyDataSize(false, inAddress, outDataSize);
        case kSlotOffset_CaptureDevice:
            return Device_GetPropertyDataSize(true, inAddress, outDataSize);
        case kSlotOffset_OutputStream:
        case kSlotOffset_CaptureStream:
            return Stream_GetPropertyDataSize(inAddress, outDataSize);
        case kSlotOffset_VolumeControl:
            return VolumeControl_GetPropertyDataSize(inAddress, outDataSize);
        case kSlotOffset_MuteControl:
            return MuteControl_GetPropertyDataSize(inAddress, outDataSize);
        default:
            return kAudioHardwareBadObjectError;
    }
}

static OSStatus CastTap_GetPropertyData(AudioServerPlugInDriverRef inDriver,
                                           AudioObjectID inObjectID,
                                           pid_t inClientProcessID,
                                           const AudioObjectPropertyAddress* inAddress,
                                           UInt32 inQualifierDataSize,
                                           const void* inQualifierData,
                                           UInt32 inDataSize,
                                           UInt32* outDataSize,
                                           void* outData) {
    (void)inClientProcessID;
    if (inDriver != gAudioServerPlugInDriverRef || inAddress == NULL || outDataSize == NULL || outData == NULL) {
        return kAudioHardwareBadObjectError;
    }
    if (inObjectID == kAudioObjectPlugInObject) {
        return PlugIn_GetPropertyData(inAddress, inQualifierDataSize, inQualifierData, inDataSize, outDataSize, outData);
    }
    int offset = -1;
    VirtualDeviceSlot* slot = FindSlotForObjectID(inObjectID, &offset);
    if (slot == NULL) {
        return kAudioHardwareBadObjectError;
    }
    switch (offset) {
        case kSlotOffset_OutputDevice:
            return Device_GetPropertyData(slot, false, inAddress, inDataSize, outDataSize, outData);
        case kSlotOffset_CaptureDevice:
            return Device_GetPropertyData(slot, true, inAddress, inDataSize, outDataSize, outData);
        case kSlotOffset_OutputStream:
            return Stream_GetPropertyData(slot, false, inAddress, inDataSize, outDataSize, outData);
        case kSlotOffset_CaptureStream:
            return Stream_GetPropertyData(slot, true, inAddress, inDataSize, outDataSize, outData);
        case kSlotOffset_VolumeControl:
            return VolumeControl_GetPropertyData(slot, inAddress, inDataSize, outDataSize, outData);
        case kSlotOffset_MuteControl:
            return MuteControl_GetPropertyData(slot, inAddress, inDataSize, outDataSize, outData);
        default:
            return kAudioHardwareBadObjectError;
    }
}

static OSStatus CastTap_SetPropertyData(AudioServerPlugInDriverRef inDriver,
                                           AudioObjectID inObjectID,
                                           pid_t inClientProcessID,
                                           const AudioObjectPropertyAddress* inAddress,
                                           UInt32 inQualifierDataSize,
                                           const void* inQualifierData,
                                           UInt32 inDataSize,
                                           const void* inData) {
    (void)inClientProcessID; (void)inQualifierDataSize; (void)inQualifierData;
    if (inDriver != gAudioServerPlugInDriverRef || inAddress == NULL) {
        return kAudioHardwareBadObjectError;
    }
    if (inObjectID == kAudioObjectPlugInObject) {
        return PlugIn_SetPropertyData(inAddress, inDataSize, inData);
    }
    int offset = -1;
    VirtualDeviceSlot* slot = FindSlotForObjectID(inObjectID, &offset);
    if (slot == NULL) {
        return kAudioHardwareBadObjectError;
    }
    switch (offset) {
        case kSlotOffset_OutputDevice:
        case kSlotOffset_CaptureDevice:
            return Device_SetPropertyData(inAddress, inDataSize, inData);
        case kSlotOffset_OutputStream:
        case kSlotOffset_CaptureStream:
            return Stream_SetPropertyData(inAddress, inDataSize, inData);
        case kSlotOffset_VolumeControl:
            return VolumeControl_SetPropertyData(slot, inAddress, inDataSize, inData);
        case kSlotOffset_MuteControl:
            return MuteControl_SetPropertyData(slot, inAddress, inDataSize, inData);
        default:
            return kAudioHardwareBadObjectError;
    }
}

//==================================================================================================
// Real-Time IO Operations
//==================================================================================================

static OSStatus CastTap_StartIO(AudioServerPlugInDriverRef inDriver,
                                   AudioObjectID inDeviceObjectID,
                                   UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != gAudioServerPlugInDriverRef) {
        return kAudioHardwareBadObjectError;
    }
    int offset = -1;
    VirtualDeviceSlot* slot = FindSlotForObjectID(inDeviceObjectID, &offset);
    if (slot == NULL || (offset != kSlotOffset_OutputDevice && offset != kSlotOffset_CaptureDevice)) {
        return kAudioHardwareBadObjectError;
    }

    pthread_mutex_lock(&gStateMutex);
    if (offset == kSlotOffset_OutputDevice) {
        if (slot->outputIOClients == 0) {
            uint64_t w = atomic_load_explicit(&slot->writeFrameIndex, memory_order_relaxed);
            atomic_store_explicit(&slot->readFrameIndex, w, memory_order_release);
            atomic_store_explicit(&slot->outputRunning, true, memory_order_release);
        }
        slot->outputIOClients += 1;
    } else {
        if (slot->captureIOClients == 0) {
            uint64_t w = atomic_load_explicit(&slot->writeFrameIndex, memory_order_acquire);
            atomic_store_explicit(&slot->readFrameIndex, w, memory_order_release);
        }
        slot->captureIOClients += 1;
    }
    pthread_mutex_unlock(&gStateMutex);

    return kAudioHardwareNoError;
}

static OSStatus CastTap_StopIO(AudioServerPlugInDriverRef inDriver,
                                  AudioObjectID inDeviceObjectID,
                                  UInt32 inClientID) {
    (void)inClientID;
    if (inDriver != gAudioServerPlugInDriverRef) {
        return kAudioHardwareBadObjectError;
    }
    int offset = -1;
    VirtualDeviceSlot* slot = FindSlotForObjectID(inDeviceObjectID, &offset);
    if (slot == NULL || (offset != kSlotOffset_OutputDevice && offset != kSlotOffset_CaptureDevice)) {
        return kAudioHardwareBadObjectError;
    }

    pthread_mutex_lock(&gStateMutex);
    if (offset == kSlotOffset_OutputDevice) {
        if (slot->outputIOClients > 0) {
            slot->outputIOClients -= 1;
        }
        if (slot->outputIOClients == 0) {
            atomic_store_explicit(&slot->outputRunning, false, memory_order_release);
        }
    } else {
        if (slot->captureIOClients > 0) {
            slot->captureIOClients -= 1;
        }
    }
    pthread_mutex_unlock(&gStateMutex);

    return kAudioHardwareNoError;
}

static OSStatus CastTap_GetZeroTimeStamp(AudioServerPlugInDriverRef inDriver,
                                            AudioObjectID inDeviceObjectID,
                                            UInt32 inClientID,
                                            Float64* outSampleTime,
                                            UInt64* outHostTime,
                                            UInt64* outSeed) {
    (void)inClientID;
    if (inDriver != gAudioServerPlugInDriverRef || outSampleTime == NULL || outHostTime == NULL || outSeed == NULL) {
        return kAudioHardwareBadObjectError;
    }
    int offset = -1;
    VirtualDeviceSlot* slot = FindSlotForObjectID(inDeviceObjectID, &offset);
    if (slot == NULL) {
        return kAudioHardwareBadObjectError;
    }

    uint64_t currentHostTime = mach_absolute_time();
    uint64_t anchor = slot->anchorHostTime;
    if (currentHostTime < anchor) {
        *outSampleTime = 0.0;
        *outHostTime = anchor;
        *outSeed = 1;
        return kAudioHardwareNoError;
    }

    Float64 ticksPerRing = gHostTicksPerFrame * (Float64)kZeroTimeStampPeriod;
    uint64_t periods = (uint64_t)((Float64)(currentHostTime - anchor) / ticksPerRing);
    *outSampleTime = (Float64)(periods * kZeroTimeStampPeriod);
    *outHostTime = anchor + (uint64_t)((Float64)periods * ticksPerRing);
    *outSeed = 1;
    return kAudioHardwareNoError;
}

static OSStatus CastTap_WillDoIOOperation(AudioServerPlugInDriverRef inDriver,
                                             AudioObjectID inDeviceObjectID,
                                             UInt32 inClientID,
                                             UInt32 inOperationID,
                                             Boolean* outWillDo,
                                             Boolean* outWillDoInPlace) {
    (void)inClientID;
    if (inDriver != gAudioServerPlugInDriverRef || outWillDo == NULL || outWillDoInPlace == NULL) {
        return kAudioHardwareBadObjectError;
    }
    int offset = -1;
    VirtualDeviceSlot* slot = FindSlotForObjectID(inDeviceObjectID, &offset);
    if (slot == NULL) {
        return kAudioHardwareBadObjectError;
    }

    *outWillDo = false;
    *outWillDoInPlace = true;

    if (offset == kSlotOffset_OutputDevice && inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        *outWillDo = true;
        *outWillDoInPlace = true;
    } else if (offset == kSlotOffset_CaptureDevice && inOperationID == kAudioServerPlugInIOOperationReadInput) {
        *outWillDo = true;
        *outWillDoInPlace = true;
    }
    return kAudioHardwareNoError;
}

static OSStatus CastTap_BeginIOOperation(AudioServerPlugInDriverRef inDriver,
                                            AudioObjectID inDeviceObjectID,
                                            UInt32 inClientID,
                                            UInt32 inOperationID,
                                            UInt32 inIOBufferFrameSize,
                                            const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID;
    (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return kAudioHardwareNoError;
}

static OSStatus CastTap_DoIOOperation(AudioServerPlugInDriverRef inDriver,
                                         AudioObjectID inDeviceObjectID,
                                         AudioObjectID inStreamObjectID,
                                         UInt32 inClientID,
                                         UInt32 inOperationID,
                                         UInt32 inIOBufferFrameSize,
                                         const AudioServerPlugInIOCycleInfo* inIOCycleInfo,
                                         void* ioMainBuffer,
                                         void* ioSecondaryBuffer) {
    (void)inStreamObjectID; (void)inClientID; (void)inIOCycleInfo; (void)ioSecondaryBuffer;
    if (inDriver != gAudioServerPlugInDriverRef || ioMainBuffer == NULL) {
        return kAudioHardwareBadObjectError;
    }
    int offset = -1;
    VirtualDeviceSlot* slot = FindSlotForObjectID(inDeviceObjectID, &offset);
    if (slot == NULL) {
        return kAudioHardwareBadObjectError;
    }

    Float32* buf = (Float32*)ioMainBuffer;

    if (offset == kSlotOffset_OutputDevice && inOperationID == kAudioServerPlugInIOOperationWriteMix) {
        uint64_t w = atomic_load_explicit(&slot->writeFrameIndex, memory_order_relaxed);
        UInt32 remaining = inIOBufferFrameSize;
        UInt32 srcOffset = 0;

        while (remaining > 0) {
            uint64_t ringPos = w & kRingBufferMask;
            UInt32 contiguous = (UInt32)(kRingBufferFrames - ringPos);
            UInt32 chunk = (remaining < contiguous) ? remaining : contiguous;

            memcpy(&slot->ringBuffer[ringPos * kChannelCount],
                   &buf[srcOffset * kChannelCount],
                   (size_t)chunk * kChannelCount * sizeof(Float32));

            w += chunk;
            srcOffset += chunk;
            remaining -= chunk;
        }
        atomic_store_explicit(&slot->writeFrameIndex, w, memory_order_release);
        return kAudioHardwareNoError;
    }

    if (offset == kSlotOffset_CaptureDevice && inOperationID == kAudioServerPlugInIOOperationReadInput) {
        if (!atomic_load_explicit(&slot->outputRunning, memory_order_acquire)) {
            memset(buf, 0, (size_t)inIOBufferFrameSize * kChannelCount * sizeof(Float32));
            return kAudioHardwareNoError;
        }

        uint64_t w = atomic_load_explicit(&slot->writeFrameIndex, memory_order_acquire);
        uint64_t r = atomic_load_explicit(&slot->readFrameIndex, memory_order_relaxed);

        if (r > w) {
            r = w;
        }
        uint64_t available = w - r;

        // If consumer fell behind, snap forward to maintain low latency
        if (available > kMaxBufferedLagFrames) {
            r = w - kTargetLeadFrames;
            available = kTargetLeadFrames;
        }

        UInt32 toCopy = (available >= inIOBufferFrameSize) ? inIOBufferFrameSize : (UInt32)available;
        UInt32 remaining = toCopy;
        UInt32 dstOffset = 0;

        while (remaining > 0) {
            uint64_t ringPos = r & kRingBufferMask;
            UInt32 contiguous = (UInt32)(kRingBufferFrames - ringPos);
            UInt32 chunk = (remaining < contiguous) ? remaining : contiguous;

            memcpy(&buf[dstOffset * kChannelCount],
                   &slot->ringBuffer[ringPos * kChannelCount],
                   (size_t)chunk * kChannelCount * sizeof(Float32));

            r += chunk;
            dstOffset += chunk;
            remaining -= chunk;
        }

        if (toCopy < inIOBufferFrameSize) {
            UInt32 padFrames = inIOBufferFrameSize - toCopy;
            memset(&buf[toCopy * kChannelCount], 0, (size_t)padFrames * kChannelCount * sizeof(Float32));
        }

        atomic_store_explicit(&slot->readFrameIndex, r, memory_order_release);
        return kAudioHardwareNoError;
    }

    return kAudioHardwareNoError;
}

static OSStatus CastTap_EndIOOperation(AudioServerPlugInDriverRef inDriver,
                                          AudioObjectID inDeviceObjectID,
                                          UInt32 inClientID,
                                          UInt32 inOperationID,
                                          UInt32 inIOBufferFrameSize,
                                          const AudioServerPlugInIOCycleInfo* inIOCycleInfo) {
    (void)inDriver; (void)inDeviceObjectID; (void)inClientID;
    (void)inOperationID; (void)inIOBufferFrameSize; (void)inIOCycleInfo;
    return kAudioHardwareNoError;
}

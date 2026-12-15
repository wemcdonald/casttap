#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DRIVER_BIN="$ROOT_DIR/build/CastTap.driver/Contents/MacOS/CastTapDriver"

if [ ! -f "$DRIVER_BIN" ]; then
    "$ROOT_DIR/Scripts/build-driver.sh"
fi

TEST_SRC="/tmp/casttap_driver_test.c"
TEST_BIN="/tmp/casttap_driver_test"

cat > "$TEST_SRC" << 'EOF'
#include <CoreAudio/AudioServerPlugIn.h>
#include <CoreFoundation/CoreFoundation.h>
#include <assert.h>
#include <dlfcn.h>
#include <math.h>
#include <stdio.h>
#include <string.h>

static CFPropertyListRef gStored = NULL;
static CFPropertyListRef gStoredLatency = NULL;

static OSStatus Mock_PropertiesChanged(AudioServerPlugInHostRef host, AudioObjectID objID, UInt32 count, const AudioObjectPropertyAddress* addrs) {
    (void)host; (void)objID; (void)count; (void)addrs;
    return kAudioHardwareNoError;
}
static OSStatus Mock_CopyFromStorage(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef* outData) {
    (void)host;
    CFPropertyListRef val = CFEqual(key, CFSTR("latency_ms_v1")) ? gStoredLatency : gStored;
    if (val) {
        CFRetain(val);
        *outData = val;
        return kAudioHardwareNoError;
    }
    *outData = NULL;
    return kAudioHardwareUnknownPropertyError;
}
static OSStatus Mock_WriteToStorage(AudioServerPlugInHostRef host, CFStringRef key, CFPropertyListRef data) {
    (void)host;
    CFPropertyListRef* slot = CFEqual(key, CFSTR("latency_ms_v1")) ? &gStoredLatency : &gStored;
    if (*slot) CFRelease(*slot);
    *slot = data;
    if (*slot) CFRetain(*slot);
    return kAudioHardwareNoError;
}
static OSStatus Mock_DeleteFromStorage(AudioServerPlugInHostRef host, CFStringRef key) {
    (void)host; (void)key;
    if (gStored) { CFRelease(gStored); gStored = NULL; }
    return kAudioHardwareNoError;
}
static OSStatus Mock_RequestDeviceConfigurationChange(AudioServerPlugInHostRef host, AudioObjectID devID, UInt64 action, void* info) {
    (void)host; (void)devID; (void)action; (void)info;
    return kAudioHardwareNoError;
}

int main(int argc, char** argv) {
    assert(argc == 2);
    void* handle = dlopen(argv[1], RTLD_NOW);
    assert(handle != NULL);

    typedef void* (*CreateFn)(CFAllocatorRef, CFUUIDRef);
    CreateFn createFn = (CreateFn)dlsym(handle, "CastTap_Create");
    assert(createFn != NULL);

    AudioServerPlugInDriverRef driver = (AudioServerPlugInDriverRef)createFn(kCFAllocatorDefault, kAudioServerPlugInTypeUUID);
    assert(driver != NULL);
    AudioServerPlugInDriverInterface* iface = *driver;

    AudioServerPlugInHostInterface host = {
        Mock_PropertiesChanged,
        Mock_CopyFromStorage,
        Mock_WriteToStorage,
        Mock_DeleteFromStorage,
        Mock_RequestDeviceConfigurationChange
    };

    // 1. Initialize with empty storage
    assert(iface->Initialize(driver, &host) == kAudioHardwareNoError);

    // 1b. Verify kAudioObjectPropertyCustomPropertyInfoList declares 'ctcf', 'ctvr', and 'ctlt'
    AudioObjectPropertyAddress custAddr = { kAudioObjectPropertyCustomPropertyInfoList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    assert(iface->HasProperty(driver, kAudioObjectPlugInObject, 0, &custAddr));
    UInt32 custSize = 0;
    assert(iface->GetPropertyDataSize(driver, kAudioObjectPlugInObject, 0, &custAddr, 0, NULL, &custSize) == kAudioHardwareNoError);
    assert(custSize == 3 * sizeof(AudioServerPlugInCustomPropertyInfo));
    AudioServerPlugInCustomPropertyInfo custInfo[3];
    UInt32 custOut = 0;
    assert(iface->GetPropertyData(driver, kAudioObjectPlugInObject, 0, &custAddr, 0, NULL, custSize, &custOut, custInfo) == kAudioHardwareNoError);
    assert(custOut == custSize);
    assert(custInfo[0].mSelector == (AudioObjectPropertySelector)'ctcf');
    assert(custInfo[0].mPropertyDataType == kAudioServerPlugInCustomPropertyDataTypeCFString);
    assert(custInfo[1].mSelector == (AudioObjectPropertySelector)'ctvr');
    assert(custInfo[1].mPropertyDataType == kAudioServerPlugInCustomPropertyDataTypeCFString);
    assert(custInfo[2].mSelector == (AudioObjectPropertySelector)'ctlt');
    assert(custInfo[2].mPropertyDataType == kAudioServerPlugInCustomPropertyDataTypeCFString);

    // 2. Push config for 2 speakers via custom property 'ctcf'
    AudioObjectPropertyAddress cfgAddr = { (AudioObjectPropertySelector)'ctcf', kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CFStringRef cfg = CFSTR("grp-stereo\tLiving Room Stereo\nkitchen\tKitchen Nest");
    assert(iface->SetPropertyData(driver, kAudioObjectPlugInObject, 0, &cfgAddr, 0, NULL, sizeof(CFStringRef), &cfg) == kAudioHardwareNoError);
    assert(gStored != NULL);

    // 3. Verify 4 total devices (2 visible output + 2 hidden capture)
    AudioObjectPropertyAddress listAddr = { kAudioPlugInPropertyDeviceList, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 dataSize = 0;
    assert(iface->GetPropertyDataSize(driver, kAudioObjectPlugInObject, 0, &listAddr, 0, NULL, &dataSize) == kAudioHardwareNoError);
    assert(dataSize == 4 * sizeof(AudioObjectID));

    // 4. Translate UIDs for output & hidden capture
    AudioObjectPropertyAddress xlateAddr = { kAudioPlugInPropertyTranslateUIDToDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CFStringRef outUID = CFSTR("com.casttap.output.grp-stereo");
    CFStringRef capUID = CFSTR("com.casttap.capture.grp-stereo");
    AudioObjectID outID = 0, capID = 0;
    UInt32 outSize = 0;
    assert(iface->GetPropertyData(driver, kAudioObjectPlugInObject, 0, &xlateAddr, sizeof(CFStringRef), &outUID, sizeof(outID), &outSize, &outID) == kAudioHardwareNoError);
    assert(iface->GetPropertyData(driver, kAudioObjectPlugInObject, 0, &xlateAddr, sizeof(CFStringRef), &capUID, sizeof(capID), &outSize, &capID) == kAudioHardwareNoError);
    assert(outID >= 100 && capID == outID + 4);

    // 5. Verify IsHidden: Output = 0, Capture = 1
    AudioObjectPropertyAddress hidAddr = { kAudioDevicePropertyIsHidden, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 outHidden = 99, capHidden = 99;
    assert(iface->GetPropertyData(driver, outID, 0, &hidAddr, 0, NULL, sizeof(UInt32), &outSize, &outHidden) == kAudioHardwareNoError);
    assert(iface->GetPropertyData(driver, capID, 0, &hidAddr, 0, NULL, sizeof(UInt32), &outSize, &capHidden) == kAudioHardwareNoError);
    assert(outHidden == 0 && capHidden == 1);

    // 5b. Verify A/V lip-sync latency property 'ctlt' updates kAudioDevicePropertyLatency on Output only
    AudioObjectPropertyAddress ctltAddr = { (AudioObjectPropertySelector)'ctlt', kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CFStringRef latStr = CFSTR("1500");
    assert(iface->SetPropertyData(driver, kAudioObjectPlugInObject, 0, &ctltAddr, 0, NULL, sizeof(CFStringRef), &latStr) == kAudioHardwareNoError);
    AudioObjectPropertyAddress latOutAddr = { kAudioDevicePropertyLatency, kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain };
    AudioObjectPropertyAddress latInAddr  = { kAudioDevicePropertyLatency, kAudioObjectPropertyScopeInput,  kAudioObjectPropertyElementMain };
    UInt32 outLat = 0, capLat = 99;
    assert(iface->GetPropertyData(driver, outID, 0, &latOutAddr, 0, NULL, sizeof(UInt32), &outSize, &outLat) == kAudioHardwareNoError);
    assert(iface->GetPropertyData(driver, capID, 0, &latInAddr,  0, NULL, sizeof(UInt32), &outSize, &capLat) == kAudioHardwareNoError);
    assert(outLat == 72000 && capLat == 0);

    // 6. Verify custom name & live rename
    AudioObjectPropertyAddress nameAddr = { kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    CFStringRef nameVal = NULL;
    assert(iface->GetPropertyData(driver, outID, 0, &nameAddr, 0, NULL, sizeof(CFStringRef), &outSize, &nameVal) == kAudioHardwareNoError);
    assert(CFEqual(nameVal, CFSTR("Living Room Stereo")));
    CFRelease(nameVal);

    CFStringRef renamedCfg = CFSTR("grp-stereo\tMain Room Pair\nkitchen\tKitchen Nest");
    assert(iface->SetPropertyData(driver, kAudioObjectPlugInObject, 0, &cfgAddr, 0, NULL, sizeof(CFStringRef), &renamedCfg) == kAudioHardwareNoError);
    assert(iface->GetPropertyData(driver, outID, 0, &nameAddr, 0, NULL, sizeof(CFStringRef), &outSize, &nameVal) == kAudioHardwareNoError);
    assert(CFEqual(nameVal, CFSTR("Main Room Pair")));
    CFRelease(nameVal);

    // 7. Verify volume & mute controls on output device
    AudioObjectID volCtrlID = outID + 2;
    AudioObjectID muteCtrlID = outID + 3;
    AudioObjectPropertyAddress volAddr = { kAudioLevelControlPropertyScalarValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    Float32 setVol = 0.42f, gotVol = 0.0f;
    assert(iface->SetPropertyData(driver, volCtrlID, 0, &volAddr, 0, NULL, sizeof(Float32), &setVol) == kAudioHardwareNoError);
    assert(iface->GetPropertyData(driver, volCtrlID, 0, &volAddr, 0, NULL, sizeof(Float32), &outSize, &gotVol) == kAudioHardwareNoError);
    assert(fabsf(gotVol - 0.42f) < 0.001f);

    AudioObjectPropertyAddress muteAddr = { kAudioBooleanControlPropertyValue, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain };
    UInt32 setMute = 1, gotMute = 0;
    assert(iface->SetPropertyData(driver, muteCtrlID, 0, &muteAddr, 0, NULL, sizeof(UInt32), &setMute) == kAudioHardwareNoError);
    assert(iface->GetPropertyData(driver, muteCtrlID, 0, &muteAddr, 0, NULL, sizeof(UInt32), &outSize, &gotMute) == kAudioHardwareNoError);
    assert(gotMute == 1);

    // 8. Verify real-time WriteMix -> ReadInput loopback ring buffer
    assert(iface->StartIO(driver, outID, 1) == kAudioHardwareNoError);
    assert(iface->StartIO(driver, capID, 2) == kAudioHardwareNoError);

    Float32 tx[512 * 2];
    Float32 rx[512 * 2];
    for (int i = 0; i < 512 * 2; ++i) {
        tx[i] = (Float32)sin((double)i * 0.05);
        rx[i] = 0.0f;
    }
    AudioServerPlugInIOCycleInfo cycle;
    memset(&cycle, 0, sizeof(cycle));
    assert(iface->DoIOOperation(driver, outID, outID + 1, 1, kAudioServerPlugInIOOperationWriteMix, 512, &cycle, tx, NULL) == kAudioHardwareNoError);
    assert(iface->DoIOOperation(driver, capID, capID + 5, 2, kAudioServerPlugInIOOperationReadInput, 512, &cycle, rx, NULL) == kAudioHardwareNoError);
    for (int i = 0; i < 512 * 2; ++i) {
        assert(fabsf(tx[i] - rx[i]) < 1e-6f);
    }

    assert(iface->StopIO(driver, capID, 2) == kAudioHardwareNoError);
    assert(iface->StopIO(driver, outID, 1) == kAudioHardwareNoError);

    // 9. Verify persistence restoration across simulated coreaudiod restart
    assert(iface->Initialize(driver, &host) == kAudioHardwareNoError);
    assert(iface->GetPropertyDataSize(driver, kAudioObjectPlugInObject, 0, &listAddr, 0, NULL, &dataSize) == kAudioHardwareNoError);
    assert(dataSize == 4 * sizeof(AudioObjectID));

    printf("ALL CastTapDriver HAL tests PASSED!\n");
    return 0;
}
EOF

clang -O2 -Wall -Wextra -Werror -framework CoreAudio -framework CoreFoundation "$TEST_SRC" -o "$TEST_BIN"
"$TEST_BIN" "$DRIVER_BIN"
rm -f "$TEST_SRC" "$TEST_BIN"

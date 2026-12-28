#pragma once
#import <Security/Security.h>
#include "Devices.h"

namespace eligibility {
inline bool host(bool send) {
    if (NSRunningApplication.currentApplication.activationPolicy != NSApplicationActivationPolicyRegular)
        return false;
    SecCodeRef code = nullptr;
    SecRequirementRef rule = nullptr;
    CFDictionaryRef info = nullptr;
    bool ok = !SecCodeCopySelf(0,&code) &&
        !SecRequirementCreateWithString(CFSTR("anchor apple generic"),0,&rule) &&
        !SecCodeCheckValidity(code,kSecCSStrictValidate,rule) &&
        !SecCodeCopySigningInformation(code,kSecCSSigningInformation,&info);
    if (ok) {
        NSDictionary *metadata = (__bridge NSDictionary *)info;
        NSDictionary *ent = metadata[(__bridge NSString *)kSecCodeInfoEntitlementsDict];
        bool hardened = ([metadata[(__bridge NSString *)kSecCodeInfoFlags] unsignedIntValue] & kSecCodeSignatureRuntime);
        ok = ![ent[@"com.apple.security.app-sandbox"] boolValue] &&
            (send || !hardened || [ent[@"com.apple.security.device.audio-input"] boolValue]);
    }
    if (info) CFRelease(info);
    if (rule) CFRelease(rule);
    if (code) CFRelease(code);
    return ok;
}
inline bool driver() {
    NSString *path = APP_CAPTURE ? @"/Library/Audio/Plug-Ins/HAL/AppCapture.driver" :
                                   @"/Library/Audio/Plug-Ins/HAL/VirtualMix.driver";
    NSString *expression = [NSString stringWithFormat:
        @"anchor apple generic and certificate leaf[subject.OU] = \"P5X9736J6B\" and identifier \"%@\"",
        BRIDGE_DRIVER_ID];
    SecStaticCodeRef code = nullptr;
    SecRequirementRef rule = nullptr;
    bool ok = !SecStaticCodeCreateWithPath((__bridge CFURLRef)[NSURL fileURLWithPath:path],0,&code) &&
              !SecRequirementCreateWithString((__bridge CFStringRef)expression,0,&rule) &&
              !SecStaticCodeCheckValidity(code,kSecCSStrictValidate,rule);
    if (rule) CFRelease(rule);
    if (code) CFRelease(code);
    return ok;
}
inline bool route(bool send, AudioDeviceID target, AudioDeviceIOProcID ownIO = nullptr) {
    pid_t pid=getpid();
    AudioObjectID process=0;
    AudioObjectPropertyAddress a{kAudioHardwarePropertyTranslatePIDToProcessObject,kAudioObjectPropertyScopeGlobal,0};
    UInt32 size=sizeof process;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject,&a,sizeof pid,&pid,&size,&process) || !process)
        return false;
    a={kAudioProcessPropertyDevices,send?kAudioObjectPropertyScopeInput:kAudioObjectPropertyScopeOutput,0};
    if (AudioObjectGetPropertyDataSize(process,&a,0,nullptr,&size) || size%sizeof(AudioDeviceID)) return false;
    if (!size) return true;
    std::vector<AudioDeviceID> list(size/sizeof(AudioDeviceID));
    if (AudioObjectGetPropertyData(process,&a,0,nullptr,&size,list.data())) return false;
    for (auto device:list) {
        UInt32 transport;
        // A duplex HAL device appears in both process scopes even when
        // this IOProc has disabled its opposite stream. Never exempt it
        // before start. Once started, verify our direction on every poll.
        if (device==target) {
            if (!ownIO || APP_CAPTURE) return false;
            AudioHardwareIOProcStreamUsage usage{};
            usage.mIOProc=reinterpret_cast<void *>(ownIO);
            usage.mNumberStreams=1;
            usage.mStreamIsOn[0]=1;
            if (!devices::read(device,kAudioDevicePropertyIOProcStreamUsage,usage,a.mScope) ||
                usage.mNumberStreams!=1 || usage.mStreamIsOn[0]) return false;
        }
        if (!devices::read(device,kAudioDevicePropertyTransportType,transport) ||
            transport==kAudioDeviceTransportTypeAggregate || transport==kAudioDeviceTransportTypeUnknown)
            return false;
    }
    return true;
}
}

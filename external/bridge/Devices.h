#pragma once
#import <AppKit/AppKit.h>
#import <CoreAudio/CoreAudio.h>
#include <vector>
#include <algorithm>

namespace devices {
template<typename T>
bool read(AudioObjectID id, AudioObjectPropertySelector key, T &value,
          AudioObjectPropertyScope scope = kAudioObjectPropertyScopeGlobal) {
    AudioObjectPropertyAddress address{key, scope, 0};
    UInt32 size = sizeof value;
    return !AudioObjectGetPropertyData(id, &address, 0, nullptr, &size, &value) && size == sizeof value;
}
inline NSString *string(AudioObjectID id, AudioObjectPropertySelector key) {
    CFStringRef value = nullptr;
    return read(id, key, value) ? CFBridgingRelease(value) : nil;
}
inline std::vector<AudioObjectID> all() {
    AudioObjectPropertyAddress a{kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, 0};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &a, 0, nullptr, &size) ||
        size % sizeof(AudioObjectID)) return {};
    std::vector<AudioObjectID> ids(size / sizeof(AudioObjectID));
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &a, 0, nullptr, &size, ids.data())) return {};
    ids.resize(size / sizeof(AudioObjectID));
    return ids;
}
inline bool valid(AudioObjectID id, NSString *driver, bool duplex) {
    AudioObjectID owner = 0;
    AudioObjectPropertyAddress a{kAudioHardwarePropertyTranslateBundleIDToPlugIn,kAudioObjectPropertyScopeGlobal,0};
    UInt32 size = sizeof owner;
    CFStringRef identifier = (__bridge CFStringRef)driver;
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject,&a,sizeof identifier,&identifier,&size,&owner) || !owner)
        return false;
    a.mSelector = kAudioPlugInPropertyDeviceList;
    if (AudioObjectGetPropertyDataSize(owner,&a,0,nullptr,&size) || !size || size%sizeof(AudioDeviceID)) return false;
    std::vector<AudioDeviceID> list(size/sizeof(AudioDeviceID));
    if (AudioObjectGetPropertyData(owner,&a,0,nullptr,&size,list.data()) ||
        std::find(list.begin(),list.end(),id)==list.end()) return false;
    UInt32 hidden, alive;
    Float64 rate;
    if (!read(id, kAudioDevicePropertyIsHidden, hidden) || hidden ||
        !read(id, kAudioDevicePropertyDeviceIsAlive, alive) || !alive ||
        !read(id, kAudioDevicePropertyNominalSampleRate, rate) || rate != 48000) return false;
    for (auto scope : {kAudioObjectPropertyScopeInput, kAudioObjectPropertyScopeOutput}) {
        AudioStreamID stream;
        AudioStreamBasicDescription format;
        if (!read(id, kAudioDevicePropertyStreams, stream, scope) ||
            !read(stream, kAudioStreamPropertyVirtualFormat, format) ||
            format.mFormatID != kAudioFormatLinearPCM || format.mSampleRate != 48000 ||
            format.mChannelsPerFrame != 2 || format.mBitsPerChannel != 32 ||
            format.mBytesPerFrame != 8 || format.mFormatFlags != kAudioFormatFlagsNativeFloatPacked)
            return false;
        if (!duplex) break;
    }
    return true;
}
}

#pragma once
#include "bridge/Devices.h"
#include "../ReaderProtocol.h"
#include <fcntl.h>
#include <poll.h>
#include <map>
#include <mutex>

#define BRIDGE_DRIVER_ID @"dev.amas.appcapture.driver"

static NSArray<NSString *> *bridgeTargets() {
    NSMutableArray *result = [NSMutableArray array];
    for (auto device : devices::all()) {
        if (!devices::valid(device, BRIDGE_DRIVER_ID, false)) continue;
        NSString *uid = devices::string(device, kAudioDevicePropertyDeviceUID);
        if (uid.length == 52 &&
            [uid rangeOfString:@"^dev\\.amas\\.appcapture\\.[0-9a-f]{32}$"
                       options:NSRegularExpressionSearch].length == 52)
            [result addObject:uid];
    }
    return result;
}

namespace capture {
struct Reader {
    int fd;
    uint32_t sequence;
    bool request(NSString *uid) {
        if (uid.length != 52 || sequence == UINT32_MAX) return false;
        ACReaderRequest request = {};
        request.version = 1;
        request.sequence = ++sequence;
        if (![uid getCString:request.uid maxLength:sizeof request.uid encoding:NSASCIIStringEncoding] ||
            write(fd, &request, sizeof request) != sizeof request) return false;
        pollfd wait{fd, POLLIN, 0};
        ACReaderReply reply{};
        return poll(&wait, 1, sequence == 1 ? 1000 : 400) == 1 && wait.revents == POLLIN &&
               read(fd, &reply, sizeof reply) == sizeof reply &&
               reply.sequence == sequence && reply.accepted == 1;
    }
};

// Non-RT. A channel is never reused across arm attempts or owner restarts.
static std::mutex lock;
static std::map<void *, Reader> readers;

static bool signedOwner(int fd) {
    pid_t pid;
    NSDictionary *peer = readerPeer(fd, &pid);
    if (!peer) return false;
    CFStringRef rule = CFSTR("anchor apple generic and certificate leaf[subject.OU] = \"P5X9736J6B\" "
       "and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and "
       "(identifier \"dev.amas.appcapture\" or identifier \"dev.amas.audiorouter.menu\")");
    SecCodeRef code = nullptr;
    SecRequirementRef requirement = nullptr;
    bool valid = !SecCodeCopyGuestWithAttributes(nullptr, (__bridge CFDictionaryRef)peer, 0, &code) &&
                 !SecRequirementCreateWithString(rule, 0, &requirement) &&
                 !SecCodeCheckValidity(code, kSecCSStrictValidate, requirement);
    if (code) CFRelease(code);
    if (requirement) CFRelease(requirement);
    return valid;
}
}

static BOOL bridgeReserve(void *context, NSString *uid) {
    std::lock_guard guard(capture::lock);
    if (!context || capture::readers.contains(context)) return NO;
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return NO;
    int one = 1;
    auto address = readerEndpoint();
    capture::Reader reader{fd, 0};
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) || fcntl(fd, F_SETFL, O_NONBLOCK) ||
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, sizeof one) ||
        connect(fd, (sockaddr *)&address, sizeof address) ||
        !capture::signedOwner(fd) || !reader.request(uid)) {
        close(fd);
        return NO;
    }
    capture::readers.emplace(context, reader);
    return YES;
}
static BOOL bridgeConfirm(void *context, NSString *uid) {
    std::lock_guard guard(capture::lock);
    auto it = capture::readers.find(context);
    return it != capture::readers.end() && it->second.sequence == 1 && it->second.request(uid);
}
static BOOL bridgeRenew(void *context, NSString *uid) {
    std::lock_guard guard(capture::lock);
    auto it = capture::readers.find(context);
    return it != capture::readers.end() && it->second.sequence >= 2 && it->second.request(uid);
}
static void bridgeRelease(void *context) {
    std::lock_guard guard(capture::lock);
    auto it = capture::readers.find(context);
    if (it == capture::readers.end()) return;
    close(it->second.fd);
    capture::readers.erase(it);
}

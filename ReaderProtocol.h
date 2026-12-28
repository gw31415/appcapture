#pragma once
#import <Foundation/Foundation.h>
#import <Security/Security.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <unistd.h>

// Separate fixed-size local protocol. No management verbs or inventory response.
// One authenticated socket per instance. The owner binds the socket to its
// epoch, revision, PID and first UID. Sequence 1 reserves, 2 confirms actual
// HAL membership, subsequent messages renew. Closing the socket cancels.
typedef struct {
    uint32_t version, sequence;
    char uid[53];
    uint8_t reserved[3];
} ACReaderRequest;
typedef struct {
    uint32_t sequence, accepted;
} ACReaderReply;

static struct sockaddr_un readerEndpoint(void) {
    struct sockaddr_un a = {};
    a.sun_family = AF_UNIX;
    a.sun_len = sizeof(a);
#ifdef AC_TEST_PERMISSION
    snprintf(a.sun_path, sizeof(a.sun_path), "%s.r", testEndpoint().sun_path);
#else
    snprintf(a.sun_path, sizeof(a.sun_path), "/tmp/dev.amas.appcapture.%u/reader-v1", getuid());
#endif
    return a;
}
static NSDictionary *readerPeer(int fd, pid_t *pid) {
    audit_token_t token;
    socklen_t n = sizeof token, p = sizeof *pid;
    uid_t user;
    gid_t group;
    if (getpeereid(fd, &user, &group) || user != getuid() ||
        getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &n) || n != sizeof token ||
        getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, pid, &p) || p != sizeof *pid || *pid <= 0 ||
        token.val[5] != (uint32_t)*pid)
        return nil;
    return @{(__bridge NSString *)kSecGuestAttributeAudit:[NSData dataWithBytes:&token length:n]};
}

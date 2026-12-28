#import "ReaderProtocol.h"

// All accesses including expiry and disconnect are serialized on controlQueue.
static NSMutableDictionary<NSNumber *, NSDictionary *> *readerLeases;
static dispatch_source_t readerServer, readerExpiry;
static NSMutableDictionary<NSNumber *, dispatch_source_t> *readerConnections;
static NSMutableDictionary<NSNumber *, NSNumber *> *readerDeadlines;

static void dropReader(NSNumber *key) {
    if (readerConnections[key]) dispatch_source_cancel(readerConnections[key]);
    [readerConnections removeObjectForKey:key];
    [readerDeadlines removeObjectForKey:key];
    [readerLeases removeObjectForKey:key];
    if (!readerConnections.count && readerExpiry)
        dispatch_source_set_timer(readerExpiry, DISPATCH_TIME_FOREVER, DISPATCH_TIME_FOREVER, 0);
}

static BOOL currentReservation(NSDictionary *r, uint64_t now) {
    return !closing && !inactive && !sleeping && !readerNeedsRecheck && permissionReady && !permissionIssue &&
           !permissionInFlight && [r[@"epoch"] isEqual:ownerEpoch] &&
           [r[@"revision"] isEqual:@(revision)] && [r[@"until"] unsignedLongLongValue] > now;
}

static void expireReaders(void) {
    uint64_t now = nowNS();
    for (NSNumber *key in readerConnections.allKeys)
        if ([readerDeadlines[key] unsignedLongLongValue] <= now ||
            (readerLeases[key] && !currentReservation(readerLeases[key], now)))
            dropReader(key);
}

static void requireReaderReview(void) {
    if (permissionReady) readerNeedsRecheck = true;
    expireReaders();
}

// Use every configured edge, including idle groups. Never call filterReaders,
// reject, persistGroup or reconcileDemand for a speculative connection.
static BOOL safeReaders(NSArray *rows, NSArray *leases, Group *edited, NSArray *next) {
    if (!rows) return NO;
    NSMutableArray *trial = rows.mutableCopy;
    NSDictionary *origins = destinations();
    for (NSDictionary *r in leases) {
        NSSet *sources = origins[r[@"uid"]];
        if (!sources.count || ![r[@"bundle"] length]) return NO;
        [trial addObject:@[r[@"bundle"], @0, @NO, sources]];
    }
    NSDictionary *bad = cycleMap(trial, YES, edited, next);
    if (!bad) return NO;
    for (Group *g in groups.allValues)
        for (NSString *key in (g == edited ? next : g->selection))
            if ([bad[g->uid] containsObject:key]) return NO;
    return YES;
}

static bool allowedWithReservations(Group *g, NSArray *next) {
    expireReaders();
    return !readerLeases.count ||
           safeReaders(processes(nil, destinations()), readerLeases.allValues, g, next);
}

static NSString *approvedReader(int fd, pid_t *pid) {
    NSDictionary *peer = readerPeer(fd, pid);
    if (!peer) return nil;
#ifdef AC_TEST_PERMISSION
    return signedRole(peer, @"dev.amas.appcapture.test.host") ? @"candidate" : nil;
#else
    SecCodeRef code = NULL;
    SecRequirementRef rule = NULL;
    CFDictionaryRef info = NULL;
    BOOL valid = !SecCodeCopyGuestWithAttributes(NULL, (__bridge CFDictionaryRef)peer, 0, &code) &&
        !SecRequirementCreateWithString(CFSTR("anchor apple generic"), 0, &rule) &&
        !SecCodeCheckValidity(code, kSecCSStrictValidate, rule) &&
        !SecCodeCopySigningInformation(code, kSecCSSigningInformation, &info);
    if (code) CFRelease(code);
    if (rule) CFRelease(rule);
    NSDictionary *metadata = CFBridgingRelease(info);
    if (!valid) return nil;
    NSDictionary *ent = metadata[(__bridge NSString *)kSecCodeInfoEntitlementsDict];
    BOOL hardened = ([metadata[(__bridge NSString *)kSecCodeInfoFlags] unsignedIntValue] &
                    kSecCodeSignatureRuntime) != 0;
    if ([ent[@"com.apple.security.app-sandbox"] boolValue] ||
        (hardened && ![ent[@"com.apple.security.device.audio-input"] boolValue])) return nil;
    NSURL *main = metadata[(__bridge NSString *)kSecCodeInfoMainExecutable];
    NSString *exe = processPath(*pid);
    if (!exe.length || ![main.URLByResolvingSymlinksInPath.path isEqual:exe]) return nil;
    // Reject nested helpers and ambiguous roots. The same bundle ID groups
    // every source and reader belonging to this process in Tap.m.
    NSString *bundle = nil;
    for (NSRunningApplication *app in runningApps()) {
        BOOL capturable = NO;
        if (!selectable(app) || !ownsProcess(app, *pid, exe, &capturable)) continue;
        if (bundle || app.processIdentifier != *pid || !capturable) return nil;
        bundle = app.bundleIdentifier;
    }
    return [metadata[(__bridge NSString *)kSecCodeInfoIdentifier] isEqual:bundle] ? bundle : nil;
#endif
}

static BOOL actualReader(pid_t pid, AudioObjectID device) {
    NSArray *objects = objectList(kAudioObjectSystemObject, address(kAudioHardwarePropertyProcessObjectList));
    for (NSNumber *object in objects) {
        pid_t owner = 0;
        UInt32 running = 0;
        AudioObjectID idNumber = object.unsignedIntValue;
        if (readWord(idNumber, kAudioProcessPropertyPID, &owner) && owner == pid &&
            readWord(idNumber, kAudioProcessPropertyIsRunningInput, &running) && running &&
            [objectList(idNumber, inputs()) containsObject:@(device)])
            return YES;
    }
    return NO;
}

static BOOL checkReader(NSNumber *key, ACReaderRequest request, pid_t pid, NSString *bundle) {
    if (request.version != 1 || !request.sequence || !bundle.length ||
        request.uid[52] || memchr(request.uid, 0, 52) ||
        memcmp(request.reserved, (uint8_t[3]){}, 3))
        return NO;
    NSString *uid = [NSString stringWithUTF8String:request.uid];
    Group *g = uid ? groups[uid] : nil;
    if (!g || !g->selection.count || malformed || unverified.count || !ownerEpoch ||
        readerNeedsRecheck || !permissionReady || permissionIssue || permissionInFlight || closing || inactive || sleeping ||
        (hostPID && (detachedDemand || nowNS() >= protectionDeadline))) return NO;
    NSDictionary *old = readerLeases[key];
    uint64_t start = nowNS();
    if (old ? (!currentReservation(old, start) || ![old[@"uid"] isEqual:uid] ||
               ![old[@"pid"] isEqual:@(pid)] || ![old[@"bundle"] isEqual:bundle] ||
               request.sequence != [old[@"seq"] unsignedIntValue] + 1)
            : request.sequence != 1) return NO;
    AudioObjectID device = translate(uid, kAudioHardwarePropertyTranslateUIDToDevice);
#ifdef AC_TEST_PERMISSION
    (void)actualReader;
    if (!device || (old && ![fixtureReaders containsObject:uid])) return NO;
#else
    if (!ownedInput(capturePlugin(), device) || (old && !actualReader(pid, device))) return NO;
#endif
    NSDictionary *candidate = @{@"pid":@(pid), @"uid":uid, @"bundle":bundle,
        @"epoch":ownerEpoch, @"revision":@(revision), @"seq":@(request.sequence),
        @"until":@(start + 3 * SECOND)};
    NSMutableDictionary *trial = readerLeases.mutableCopy;
    trial[key] = candidate;
    if (!safeReaders(processes(nil, destinations()), trial.allValues, nil, nil) ||
        nowNS() - start >= SECOND / 2 || (old && !currentReservation(old, nowNS())))
        return NO;
    readerLeases[key] = candidate;
    readerDeadlines[key] = candidate[@"until"];
    return YES;
}

static void acceptReader(int fd) {
    int client = accept(fd, NULL, NULL);
    if (client < 0) return;
    configure(client);
    pid_t pid = 0;
    NSString *bundle = approvedReader(client, &pid);
    if (!bundle || readerConnections.count >= 64) {
        close(client);
        return;
    }
    NSNumber *key = @(client);
    dispatch_source_t source = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, client, 0, controlQueue);
    if (!readerConnections.count)
        dispatch_source_set_timer(readerExpiry, DISPATCH_TIME_NOW, SECOND / 2, SECOND / 10);
    readerConnections[key] = source;
    readerDeadlines[key] = @(nowNS() + 3 * SECOND);
    __block ACReaderRequest request = {};
    __block size_t offset = 0;
    dispatch_source_set_event_handler(source, ^{
        ssize_t n = read(client, (char *)&request + offset, sizeof request - offset);
        if (n <= 0) { dropReader(key); return; }
        offset += n;
        if (offset < sizeof request) return;
        offset = 0;
        pid_t current = 0;
        BOOL ok = [approvedReader(client, &current) isEqual:bundle] && current == pid &&
                  [readerDeadlines[key] unsignedLongLongValue] > nowNS() &&
                  checkReader(key, request, pid, bundle);
        ACReaderReply reply = {request.sequence, (uint32_t)ok};
        if (write(client, &reply, sizeof reply) != sizeof reply || !ok)
            dropReader(key);
    });
    dispatch_source_set_cancel_handler(source, ^{ close(client); });
    dispatch_resume(source);
}

static void startReaders(void) {
    struct sockaddr_un a = readerEndpoint();
    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) return;
    configure(fd);
    unlink(a.sun_path);
    if (bind(fd, (struct sockaddr *)&a, sizeof a) || listen(fd, 8)) { close(fd); return; }
    readerLeases = [NSMutableDictionary dictionary];
    readerConnections = [NSMutableDictionary dictionary];
    readerDeadlines = [NSMutableDictionary dictionary];
    readerServer = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, fd, 0, controlQueue);
    dispatch_source_set_event_handler(readerServer, ^{ acceptReader(fd); });
    dispatch_source_set_cancel_handler(readerServer, ^{ close(fd); });
    dispatch_resume(readerServer);
    readerExpiry = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, controlQueue);
    dispatch_source_set_event_handler(readerExpiry, ^{ expireReaders(); });
    dispatch_resume(readerExpiry);
}

static void stopReaders(void) {
    if (!readerServer) return;
    dispatch_source_cancel(readerServer);
    dispatch_source_cancel(readerExpiry);
    readerServer = readerExpiry = nil;
    for (NSNumber *key in readerConnections.allKeys) dropReader(key);
    struct sockaddr_un a = readerEndpoint();
    unlink(a.sun_path);
}

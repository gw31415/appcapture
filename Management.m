// The menu and the signed control endpoint share the same mutations. All
// group decisions, including permission callbacks, run on the owner queue.
static void stop(void) {
    for (Group *g in groups.allValues)
        disarm(g);
    ar_stop_watch();
}
static void pauseForReview(void) {
    stop();
    message = @"入力の使用状況を確認できません";
}
// Loss of the control socket revokes routed demand, not the old graph.
// Keep the graph and process-exit source until fresh protection arrives.
// The host includes draining destinations in its replacement snapshot.
static NSSet *detachedDemand;
static uint64_t protectionDeadline;
static void detachTransfer(void) {
    if (!hostPID || detachedDemand)
        return;
    detachedDemand = routeDemand ?: [NSSet set];
    routeDemand = nil;
    if (timer && !closing)
        reconcileDemand();
}
static void endTransfer(void) {
    detachedDemand = nil;
    protectionDeadline = 0;
    routeDemand = nil;
    if (hostLifetime)
        dispatch_source_cancel(hostLifetime);
    hostLifetime = nil;
    hostPID = 0;
    downstream = nil;
    generation = 0;
    lastScan = 0;
    if (timer && !closing)
        reconcileDemand();
}
static bool acceptTransfer(pid_t pid) {
    if (pid <= 0 || kill(pid, 0))
        return false;
    if (hostPID)
        return hostPID == pid;
    if (pid == getpid()) {
        hostPID = pid;
        return true;
    }
    hostLifetime = dispatch_source_create(DISPATCH_SOURCE_TYPE_PROC, pid, DISPATCH_PROC_EXIT,
                                          controlQueue ?: dispatch_get_main_queue());
    if (!hostLifetime)
        return false;
    hostPID = pid;
    dispatch_source_set_event_handler(hostLifetime, ^{
      if (hostPID == pid)
          endTransfer();
    });
    dispatch_resume(hostLifetime);
    if (kill(pid, 0)) {
        endTransfer();
        return false;
    }
    return true;
}
static NSString *groupID(Group *g) {
    return [@"app-" stringByAppendingString:g->uid.pathExtension];
}
static NSArray *availableApps(Group *g) {
    NSArray *rows = processes(nil, destinations());
    NSArray *apps = applications();
    if (!rows || !apps)
        return nil;
    NSSet *bad = forbidden(rows)[g->uid];
    if (!bad)
        return nil;
    NSMutableArray *items = [NSMutableArray array];
    for (NSDictionary *app in apps)
        if (![bad containsObject:app[@"id"]])
            [items addObject:app];
    return items;
}
static NSDictionary *identityRow(Group *g) {
    return @{@"uid" : g->uid, @"id" : groupID(g), @"name" : g->name};
}
// Candidate scans are advisory and demand-driven. Only the control queue
// touches live group state. A put rechecks additions against current readers.
static NSArray *panelApps, *panelProcesses;
static uint64_t panelScanTime;
static NSString *scanningEpoch;
static NSDictionary *panelOrigins;
static void scanPanel(void) {
    NSDictionary *origins = destinations();
    if (panelScanTime && ![panelOrigins isEqual:origins]) {
        panelScanTime = 0;
        panelApps = panelProcesses = nil;
    }
    if (scanningEpoch || (panelScanTime && nowNS() - panelScanTime < SECOND / 2))
        return;
    NSString *epoch = ownerEpoch;
    scanningEpoch = epoch;
    // Reply with the selection first. Never wait for process or app discovery
    // on the queue that also reconciles active audio.
    dispatch_async(controlQueue, ^{
        if (![ownerEpoch isEqual:epoch]) return;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            @autoreleasepool {
                NSArray *rows = processes(nil, origins);
                NSArray *items = rows ? applications() : nil;
                dispatch_async(controlQueue, ^{
                    if (![ownerEpoch isEqual:epoch]) return;
                    scanningEpoch = nil;
                    if (![origins isEqual:destinations()]) return;
                    panelOrigins = origins;
                    panelApps = items;
                    panelProcesses = rows;
                    panelScanTime = nowNS();
                });
            }
        });
    });
}
static NSDictionary *panelDevice(Group *g, NSDictionary *bad) {
    NSMutableDictionary *row = identityRow(g).mutableCopy;
    [row addEntriesFromDictionary:@{
        @"permission":permissionState(), @"bundle_ids":g->selection, @"unavailable_ids":[bad[g->uid] allObjects] ?: @[],
        @"refused":g->excluded ?: @[], @"message":g->saveIssue ?: g->error ?: @""
    }];
    return row;
}
static NSDictionary *panelData(Group *target) {
    scanPanel();
    NSDictionary *bad = panelProcesses ? forbidden(panelProcesses) : nil;
    NSMutableDictionary *value = [@{
        @"items":panelApps ?: @[], @"candidates_pending":(panelScanTime ? @NO : @YES),
        @"message":panelScanTime && !panelApps ? @"音源アプリを確認できません" : @""
    } mutableCopy];
    if (target) {
        value[@"device"] = panelDevice(target, bad);
    } else {
        // Private standalone window only, never part of the public list.
        NSMutableArray *rows = [NSMutableArray array];
        for (NSString *uid in orderedIDs(groups))
            [rows addObject:panelDevice(groups[uid], bad)];
        value[@"groups"] = rows;
        value[@"owner_epoch"] = ownerEpoch;
        value[@"revision"] = @(revision);
        value[@"inventory_error"] = (malformed || unverified.count) ? @YES : @NO;
        if (message.length)
            value[@"message"] = message;
    }
    return value;
}
static NSDictionary *groupSnapshot(void) {
    NSMutableArray *rows = [NSMutableArray array];
    for (NSString *uid in orderedIDs(groups)) {
        Group *g = groups[uid];
        NSString *summary = [NSString stringWithFormat:@"音源アプリ %lu 件", g->selection.count];
        NSMutableDictionary *display = [@{@"summary":summary, @"empty":(g->selection.count ? @NO : @YES)} mutableCopy];
        if (g->saveIssue.length || g->error.length)
            display[@"message"] = g->saveIssue ?: g->error;
        [rows addObject:@{@"uid":uid, @"name":g->name, @"display":display}];
    }
    return @{@"state":@"ready", @"revision":@(revision), @"groups":rows};
}
static int32_t problem(int32_t result, NSString *reason) {
    message = reason;
    return result;
}
static int32_t commitSelection(Group *g, NSArray *next) {
    if (g->armed)
        disarm(g);
    NSArray *old = g->selection;
    g->selection = next.copy;
    g->retryAfter = 0;
    NSString *key = removalKey(g);
    NSMutableSet *removed = [NSMutableSet setWithArray:[refusals stringArrayForKey:key] ?: @[]];
    if (!persistGroup(g)) {
        // Apply removals immediately. Never enable additions that did not
        // commit. Keep future saves of unrelated groups safe as well.
        NSMutableArray *kept = [NSMutableArray array];
        for (NSString *source in old) {
            if ([next containsObject:source])
                [kept addObject:source];
            else
                [removed addObject:source];
        }
        g->selection = kept.copy;
        if (![old isEqual:g->selection]) {
            [refusals setObject:removed.allObjects forKey:key];
            recordSelection(g);
            changedGroups();
        }
        g->saveIssue = [NSString stringWithFormat:@"音源の変更を保存できません。%@", message ?: @""];
        return problem(ADS_OUTCOME_UNKNOWN, g->saveIssue);
    }
    [removed minusSet:[NSSet setWithArray:next]];
    if (removed.count)
        [refusals setObject:removed.allObjects forKey:key];
    else
        [refusals removeObjectForKey:key];
    g->saveIssue = nil;
    NSMutableArray *excluded = g->excluded.mutableCopy;
    [excluded removeObjectsInArray:next];
    g->excluded = excluded;
    rememberExclusions(g);
    g->error = nil;
    changedGroups();
    message = @"";
    return ADS_OK;
}
static int32_t setSelection(Group *g, NSArray *next) {
    if (![next isKindOfClass:NSArray.class] || next.count > 1024)
        return ADS_INVALID;
    NSMutableSet *added = [NSMutableSet set];
    for (NSString *key in next) {
        if (![key isKindOfClass:NSString.class] || !key.length ||
            [key lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 255 ||
            [key rangeOfCharacterFromSet:NSCharacterSet.whitespaceAndNewlineCharacterSet].length ||
            [key rangeOfCharacterFromSet:NSCharacterSet.controlCharacterSet].length ||
            [added containsObject:key])
            return ADS_INVALID;
        [added addObject:key];
    }
    [added minusSet:[NSSet setWithArray:g->selection]];
    BOOL adding = added.count > 0;
    if (adding) {
        if (!allowedWithReservations(g, next))
            return problem(ADS_DENIED, @"受信中の音声が戻る可能性があります。DAW で受信を停止してください。");
        for (NSDictionary *app in availableApps(g))
            [added removeObject:app[@"id"]];
        if (added.count)
            return problem(ADS_DENIED, @"音源アプリを選び直してください");
    }
    if ([g->selection isEqual:next] && !g->saveIssue)
        return ADS_OK;
    int32_t result = commitSelection(g, next);
    if (!result && adding) reconsiderPermission();
    return result;
}
static int32_t editGroup(Group *g, NSString *name) {
    if (g->armed)
        return problem(ADS_BUSY, @"この入力を使用中のアプリで、別の入力に切り替えてください");
    NSString *uid = g->uid;
    NSUUID *uuid = [[NSUUID alloc] initWithUUIDString:registry[uid][@"uuid"]];
    NSString *issue = updateDevice(uuid, name);
    if (issue)
        return problem(ADS_OUTCOME_UNKNOWN, issue);
    NSDictionary *record = registry[uid];
    NSString *old = g->name;
    if (name)
        g->name = name;
    else
        [registry removeObjectForKey:uid];
    if (!(name ? persistGroup(g) : saveDevices())) {
        registry[uid] = record;
        g->name = old;
        NSString *rollback = updateDevice(uuid, old);
        if (rollback)
            message = rollback;
        return ADS_OUTCOME_UNKNOWN;
    }
    if (!name) {
        [groups removeObjectForKey:uid];
        [refusals removeObjectForKey:uid];
        [refusals removeObjectForKey:removalKey(g)];
    }
    changedGroups();
    message = @"";
    return ADS_OK;
}
static Group *addGroup(NSString *name) {
    if (groups.count >= MaxGroups || malformed) {
        message =
            malformed ? @"groups.json の内容を確認してください" : @"仮想デバイス数の上限に達しました";
        return nil;
    }
    NSString *uid = createDevice(name);
    if (!uid)
        return nil;
    changedGroups();
    message = @"";
    return groups[uid] = restore(uid);
}
static bool positiveNumber(id n) {
    return [n isKindOfClass:NSNumber.class] &&
           CFGetTypeID((__bridge CFTypeRef)n) != CFBooleanGetTypeID() &&
           [n unsignedLongLongValue] &&
           [[n stringValue] isEqual:@([n unsignedLongLongValue]).stringValue];
}
static int32_t protect(NSDictionary *args, pid_t pid) {
    NSDictionary *mapping = args[@"downstream"];
    if (!positiveNumber(args[@"generation"]) || ![mapping isKindOfClass:NSDictionary.class] ||
        mapping.count > 2 * MaxGroups || args[@"uids"] ||
        ![args[@"demand"] isKindOfClass:NSArray.class] || [args[@"demand"] count] > MaxGroups)
        return ADS_INVALID;
    for (NSString *uid in args[@"demand"])
        if (![uidFor(inputUUID(uid)) isEqual:uid] || !mapping[uid])
            return ADS_INVALID;
    NSSet *requested = [NSSet setWithArray:args[@"demand"]];
    NSMutableDictionary *next = [NSMutableDictionary dictionary];
    for (NSString *uid in mapping) {
        NSArray *targets = mapping[uid];
        if (![uidFor(inputUUID(uid)) isEqual:uid] || ![targets isKindOfClass:NSArray.class] ||
            targets.count > 1024)
            return ADS_INVALID;
        for (NSString *key in targets)
            if (![key isKindOfClass:NSString.class] || !key.length || key.length > 4096)
                return ADS_INVALID;
        if (targets.count)
            next[uid] = [NSSet setWithArray:targets];
    }
    uint64_t value = [args[@"generation"] unsignedLongLongValue];
    if (!acceptTransfer(pid))
        return ADS_BUSY;
    if (!downstream)
        downstream = @{};
    if (value < generation || (value == generation && (![next isEqual:downstream] ||
        ![requested isEqual:(detachedDemand ?: routeDemand ?: [NSSet set])])))
        return ADS_CONFLICT;
    if (![next isEqual:downstream]) {
        // Revoke delivery before checking the old and new readers. The host
        // retains both sets until the old routes have drained.
        uintptr_t affected = 0;
        for (Group *g in groups.allValues)
            if (g->ring && ![(downstream[g->uid] ?: [NSSet set])
                               isEqual:(next[g->uid] ?: [NSSet set])])
                affected |= tokenFor(g);
        if (affected)
            ar_input_changed(affected);
        NSDictionary *previous = downstream;
        NSMutableDictionary *both = next.mutableCopy;
        for (NSString *uid in previous)
            both[uid] = [previous[uid] setByAddingObjectsFromSet:next[uid] ?: [NSSet set]];
        downstream = both;
        NSArray *rows = processes(nil, destinations());
        if (!rows) {
            downstream = previous;
            pauseForReview();
            return ADS_OUTCOME_UNKNOWN;
        }
        filterReaders(rows);
        if (!inspect(false)) {
            downstream = previous;
            return ADS_OUTCOME_UNKNOWN;
        }
        downstream = next;
        lastScan = 0;
    }
    detachedDemand = nil;
    protectionDeadline = nowNS() + 3 * SECOND;
    routeDemand = requested;
    generation = value;

    return ADS_OK;
}
static int32_t manage(NSDictionary *q, pid_t pid, NSMutableDictionary *out) {
    NSString *op = q[@"op"];
    NSDictionary *args = q[@"args"] ?: @{};
    if (![args isKindOfClass:NSDictionary.class] || ![op isKindOfClass:NSString.class] || pid < 0)
        return ADS_INVALID;
    if ([op isEqual:@"appcapture.status"]) {
        if (args.count)
            return ADS_INVALID;
        if (malformed || unverified.count)
            return problem(ADS_OUTCOME_UNKNOWN, message.length ? message : @"入力の設定を読み込めません");
        [out addEntriesFromDictionary:groupSnapshot()];
        return ADS_OK;
    }
    if ([op isEqual:@"appcapture.protect"])
        return protect(args, pid);
    if (pid && (hostPID != pid || !generation || detachedDemand))
        return ADS_DENIED;
    NSString *name = args[@"name"];
    if ([op isEqual:@"appcapture.create"] || [op isEqual:@"appcapture.rename"]) {
        if (![name isKindOfClass:NSString.class])
            return ADS_INVALID;
        name =
            [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!name.length)
            return ADS_INVALID;
    }
    if ([op isEqual:@"appcapture.create"]) {
        if (args.count != 1) return ADS_INVALID;
        Group *g = addGroup(name);
        if (!g)
            return ADS_OUTCOME_UNKNOWN;
        out[@"uid"] = g->uid;
        out[@"name"] = g->name;
        return ADS_OK;
    }
    NSString *uid = args[@"uid"];
    Group *g = [uid isKindOfClass:NSString.class] ? groups[uid] : nil;
    if (!g)
        return ADS_CONFLICT;
    if (!positiveNumber(args[@"expected_revision"]) ||
        ![args[@"expected_revision"] isEqual:@(revision)])
        return ADS_CONFLICT;
    if ([op isEqual:@"appcapture.panel"] && args.count == 2) {
        out[@"uid"] = uid;
        out[@"revision"] = @(revision);
        out[@"panel"] = panelData(g);
        return ADS_OK;
    }
    if ([op isEqual:@"appcapture.put"] && args.count == 3) {
        NSDictionary *payload = args[@"payload"];
        if (![payload isKindOfClass:NSDictionary.class] || payload.count != 2)
            return ADS_INVALID;
        if (![groupID(g) isEqual:payload[@"id"]])
            return ADS_CONFLICT;
        if ([payload[@"prepare_capture"] isEqual:@YES])
            return prepareCapture();
        return setSelection(g, payload[@"bundle_ids"]);
    }
    if ([op isEqual:@"appcapture.rename"] && args.count == 3)
        return editGroup(g, name);
    if ([op isEqual:@"appcapture.remove"] && args.count == 2)
        return editGroup(g, nil);
    return ADS_INVALID;
}

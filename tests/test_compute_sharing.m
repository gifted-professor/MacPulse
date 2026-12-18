/* 算力共享 against a throwaway HOME. Never touches the real policy or SessionMesh. */
#import "../v2/ui/MPComputeSharing.h"

static void require(BOOL passed, NSString *what) {
    if (!passed) { fprintf(stderr, "FAIL compute sharing: %s\n", what.UTF8String); exit(1); }
}

static NSString *policyPath, *statusPath;
static double now = 1797307200;                        /* 2026-12-15 12:00 Beijing */

static void put(NSString *path, id content, int mode) {
    NSData *d = [content isKindOfClass:NSString.class] ? [content dataUsingEncoding:NSUTF8StringEncoding]
                                                       : [NSJSONSerialization dataWithJSONObject:content options:0 error:NULL];
    unlink(path.fileSystemRepresentation);
    require([d writeToFile:path atomically:NO] && chmod(path.fileSystemRepresentation, (mode_t)mode) == 0, @"fixture");
}
static int modeOf(NSString *path) {
    struct stat st;
    return lstat(path.fileSystemRepresentation, &st) ? -1 : (int)(st.st_mode & 07777);
}
static NSDictionary *policyJSON(void) {
    return [NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:policyPath] ?: NSData.data options:0 error:NULL];
}
static NSString *dump(NSMenu *menu) {
    NSMutableString *s = [NSMutableString string];
    for (NSMenuItem *i in menu.itemArray) {
        [s appendFormat:@"%@%@%@\n", i.state ? @"✓" : @"", i.title, i.isSeparatorItem ? @"--" : i.enabled || i.submenu ? @"" : @" [只读]"];
        if (i.submenu) [s appendString:[[@"\t" stringByAppendingString:[[dump(i.submenu) stringByTrimmingCharactersInSet:NSCharacterSet.newlineCharacterSet]
                           stringByReplacingOccurrencesOfString:@"\n" withString:@"\n\t"]] stringByAppendingString:@"\n"]];
    }
    return s;
}
static NSMenuItem *find(NSMenu *menu, NSString *prefix) {
    for (NSMenuItem *i in menu.itemArray) {
        if ([i.title hasPrefix:prefix]) return i;
        NSMenuItem *hit = i.submenu ? find(i.submenu, prefix) : nil;
        if (hit) return hit;
    }
    return nil;
}
static void press(NSMenuItem *i) {
    require(i.enabled && i.target && [i.target respondsToSelector:i.action], [@"menu item unusable: " stringByAppendingString:i.title ?: @"?"]);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    [i.target performSelector:i.action withObject:i];
#pragma clang diagnostic pop
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        char base[] = "/tmp/mp-share.XXXXXX";
        NSString *home = @(mkdtemp(base) ?: "");
        require(home.length > 0, @"temp home");
        NSFileManager *fm = NSFileManager.defaultManager;
        NSString *configDir = [home stringByAppendingPathComponent:@".local/session-mesh-compute"];
        NSString *stateDir = [home stringByAppendingPathComponent:@".local/session-mesh-compute"];
        policyPath = [configDir stringByAppendingPathComponent:@"compute-sharing.json"];
        statusPath = [stateDir stringByAppendingPathComponent:@"compute-status.json"];

        MPComputeSharing *share = [MPComputeSharing new];
        __block NSString *reported = nil, *asked = nil;
        __block BOOL answer = YES;
        share.home = home;
        share.clock = ^{ return now; };
        share.report = ^(NSString *t, NSString *d) { reported = [NSString stringWithFormat:@"%@ %@", t, d]; };
        share.confirm = ^BOOL(NSString *t, NSString *d, NSString *b) { asked = [NSString stringWithFormat:@"%@ %@ %@", t, d, b]; return answer; };
        NSMenu *menu = share.widgetMenu;
        NSMenu *(^open)(void) = ^{ [menu.delegate menuNeedsUpdate:menu]; return menu; };
        NSDictionary *pair = @{ @"member_id": @"m1", @"project_id": @"p1" };

        /* 1. Nothing exists: locked, unavailable, and looking creates nothing. */
        require([[share loadPolicy].mode isEqual:@"locked"] && ![share loadPolicy].problem, @"missing must lock");
        require([dump(open()) containsString:@"算力共享：已锁定"] && [dump(menu) containsString:@"SessionMesh 服务连接不可用"], @"empty menu");
        require(!find(menu, @"停止新外借") && ![fm fileExistsAtPath:[home stringByAppendingPathComponent:@".local"]], @"read created files");
        press(find(menu, @"添加成员与项目"));
        require([reported containsString:@"暂时无法添加"], @"add must need a live member list");

        /* 2. Status: fresh, stale, future and malformed. */
        require([fm createDirectoryAtPath:stateDir withIntermediateDirectories:YES attributes:@{ NSFilePosixPermissions: @0700 } error:NULL], @"state dir");
        NSMutableDictionary *status = [@{ @"version": @1, @"updated_at": @(now - 15), @"level": @"yellow", @"reason": @"正在导出\n成片",
            @"members": @[ @{ @"id": @"m1", @"name": @"剪辑甲" }, @{ @"id": @"m2", @"name": @"剪辑甲" } ],
            @"projects": @[ @{ @"id": @"p1", @"name": @"样片‮项目" } ],
            @"holds": @[ @{ @"member_id": @"m1", @"project_id": @"p1", @"profile": @"gpu", @"since": @(now - 720), @"state": @"running" },
                         @{ @"member_id": @"m2", @"project_id": @"p1", @"profile": @"light", @"since": @(now - 60), @"state": @"unknown" } ] } mutableCopy];
        put(statusPath, status, 0600);
        NSString *text = dump(open());
        require([text containsString:@"正在外借 2 单"] && [text containsString:@"剪辑甲（m1） · 样片 项目 · GPU 图片预览 · 已运行 12 分钟"], text);
        require([text containsString:@"状态待核实，仍算占用"] && [text containsString:@"本机负载：偏高，正在导出 成片"], text);
        require([text containsString:@"更新于 11:59:45（北京时间）"], text);
        status[@"updated_at"] = @(now);
        put(statusPath, status, 0600);
        text = dump(open());
        require([text containsString:@"当前机主预留和理论余量未知"] && ![text containsString:@"理论余量 · CPU"], @"legacy v1 has no estimate");

        /* Extended v1. Keep nil distinct from a measured zero and never
         * synthesize a current number from a color or authorization. */
        [status addEntriesFromDictionary:@{ @"reserve_pct": @25, @"room_cpu": @41, @"room_gpu": @13, @"max_jobs": @4 }];
        put(statusPath, status, 0600);
        text = dump(open());
        require([text containsString:@"机主预留 · CPU 和 GPU 各 25%"] && [text containsString:@"理论余量 · CPU 41% · GPU 13%"], text);
        require([text containsString:@"已锁定，即使有余量也不接新单"] && ![fm fileExistsAtPath:policyPath], text);
        require([text containsString:@"正在外借 2 / 4 单 · CPU 0 · GPU 1 · 问答 1"], text);
        require([text containsString:@"持续空闲时预留 20%，平时 25%，忙时 30%"] &&
                [text containsString:@"最多同时 4 单 · CPU 预览最多 3 单 · GPU 预览最多 2 单"] &&
                [text containsString:@"独立问答最多 2 单，每人 1 单"], text);
        NSMutableDictionary *snapshot = [status mutableCopy];
        snapshot[@"holds"] = [status[@"holds"] arrayByAddingObjectsFromArray:@[
            @{ @"member_id": @"m1", @"project_id": @"p1", @"profile": @"gpu", @"since": @(now - 5), @"state": @"running" },
            @{ @"member_id": @"m1", @"project_id": @"p1", @"profile": @"cpu", @"since": @(now - 2), @"state": @"running" } ]];
        snapshot[@"reserve_pct"] = @30;
        snapshot[@"room_cpu"] = @0;
        snapshot[@"room_gpu"] = NSNull.null;
        put(statusPath, snapshot, 0600);
        text = dump(open());
        require([text containsString:@"正在外借 4 / 4 单 · CPU 1 · GPU 2 · 问答 1"] &&
                [text containsString:@"机主预留 · CPU 和 GPU 各 30%"] && [text containsString:@"理论余量 · CPU 0% · GPU 未知"], text);
        /* A switch back to locked does not release work already in flight. */
        NSDictionary *native = @{ @"member_id": @"m2", @"project_id": @"p1", @"profile": @"native",
                                  @"since": @(now - 185), @"state": @"running" };
        NSMutableDictionary *unknown = [native mutableCopy];
        unknown[@"state"] = @"unknown";
        snapshot[@"holds"] = @[ native, unknown, native, status[@"holds"][0] ];
        put(statusPath, snapshot, 0600);
        text = dump(open());
        require([text containsString:@"正在外借 4 / 4 单 · CPU 0 · GPU 1 · 问答 0 · 本机工具 3"] &&
                [text containsString:@"剪辑甲（m2） · 样片 项目 · 本机工具 · 已运行 3 分钟"] &&
                [text containsString:@"本机工具 · 状态待核实，仍算占用"] && [text containsString:@"已锁定"], text);
        unknown[@"profile"] = @"unrecognized";
        put(statusPath, snapshot, 0600);
        require([dump(open()) containsString:@"占用记录格式不符"], @"unknown profile accepted");
        snapshot = [status mutableCopy];
        snapshot[@"reserve_pct"] = @20;
        snapshot[@"room_cpu"] = @80;
        snapshot[@"room_gpu"] = @79;
        snapshot[@"updated_at"] = @(now - 6);
        put(statusPath, snapshot, 0600);
        text = dump(open());
        require([text containsString:@"机主预留 · CPU 和 GPU 各 20%"] && [text containsString:@"理论余量 · CPU 80% · GPU 79%"], text);
        for (NSDictionary *change in @[ @{ @"reserve_pct": NSNull.null }, @{ @"reserve_pct": @23 }, @{ @"reserve_pct": @"25" },
                                        @{ @"max_jobs": @2 }, @{ @"updated_at": @(now - 6.1) }, @{ @"updated_at": @(now + 1) },
                                        @{ @"level": @"unknown" } ]) {
            snapshot = [status mutableCopy];
            [snapshot addEntriesFromDictionary:change];
            put(statusPath, snapshot, 0600);
            text = dump(open());
            require([text containsString:@"正在外借 2"] && [text containsString:@"当前机主预留和理论余量未知"] &&
                    ![text containsString:@"理论余量 · CPU"], change.description);
        }
        for (id invalid in @[ @81, @(-1), @0.5, @YES, @"42", NSNull.null ]) {
            snapshot = [status mutableCopy];
            snapshot[@"room_cpu"] = invalid;
            put(statusPath, snapshot, 0600);
            require([dump(open()) containsString:@"理论余量 · CPU 未知 · GPU 13%"], @"invalid CPU estimate");
        }
        /* Five readings of the scheduling fields. null is "nobody", never an Agent member. */
        NSString *agentID = @"mb_0123456789ab";
        NSDictionary *jobs4 = @{ @"max_jobs": @4 }, *jobs6 = @{ @"max_jobs": @6 };
        NSArray *cases = @[
            @[ @(MPShareSchedulingStandard), jobs4, @{} ],
            @[ @(MPShareSchedulingStandard), jobs4, @{ @"scheduling_member_id": NSNull.null } ],
            @[ @(MPShareSchedulingStandard), jobs4, @{ @"scheduling_member_id": NSNull.null, @"agent_scheduling": @NO } ],
            @[ @(MPShareSchedulingAgent), jobs6, @{ @"scheduling_member_id": agentID, @"agent_scheduling": @YES } ],
            @[ @(MPShareSchedulingConflict), jobs6, @{ @"scheduling_member_id": NSNull.null, @"agent_scheduling": @YES } ],
            @[ @(MPShareSchedulingConflict), jobs4, @{ @"scheduling_member_id": NSNull.null, @"agent_scheduling": @YES } ],
            @[ @(MPShareSchedulingConflict), jobs4, @{ @"scheduling_member_id": agentID, @"agent_scheduling": @YES } ],
            @[ @(MPShareSchedulingConflict), jobs4, @{ @"scheduling_member_id": agentID, @"agent_scheduling": @NO } ],
            @[ @(MPShareSchedulingConflict), jobs4, @{ @"scheduling_member_id": agentID } ],
            @[ @(MPShareSchedulingConflict), jobs6, @{ @"scheduling_member_id": NSNull.null } ],
            @[ @(MPShareSchedulingConflict), @{}, @{ @"scheduling_member_id": agentID, @"agent_scheduling": @YES } ],
            @[ @(MPShareSchedulingMalformed), jobs4, @{ @"scheduling_member_id": @"" } ],
            @[ @(MPShareSchedulingMalformed), jobs4, @{ @"scheduling_member_id": @7 } ],
            @[ @(MPShareSchedulingMalformed), jobs6, @{ @"scheduling_member_id": @"m1", @"agent_scheduling": @YES } ],
            @[ @(MPShareSchedulingMalformed), jobs6, @{ @"scheduling_member_id": agentID, @"agent_scheduling": @1 } ],
            @[ @(MPShareSchedulingMalformed), @{ @"max_jobs": @"4" }, @{} ],
            @[ @(MPShareSchedulingMalformed), @{ @"max_jobs": @5 }, @{} ],
            @[ @(MPShareSchedulingNoCapacity), @{}, @{} ],
            @[ @(MPShareSchedulingNoCapacity), @{ @"max_jobs": NSNull.null }, @{ @"scheduling_member_id": NSNull.null } ] ];
        for (NSArray *c in cases) {
            MPShareScheduling expected = [c[0] integerValue];
            snapshot = [status mutableCopy];
            [snapshot removeObjectForKey:@"max_jobs"];
            [snapshot addEntriesFromDictionary:c[1]];
            [snapshot addEntriesFromDictionary:c[2]];
            put(statusPath, snapshot, 0600);
            MPShareStatus *read = [share loadStatus];
            BOOL sound = expected == MPShareSchedulingStandard || expected == MPShareSchedulingAgent;
            require(!read.problem && read.scheduling == expected && read.maxJobs == (sound ? [c[1][@"max_jobs"] integerValue] : 0) &&
                    (read.reservePct != nil) == sound && (read.schedulingMemberID != nil) == (expected == MPShareSchedulingAgent), c.description);
            text = dump(open());
            BOOL standard = expected == MPShareSchedulingStandard;
            require([text containsString:@"正在外借 2 / 4 单"] == standard && [text containsString:@"理论余量 · CPU 41% · GPU 13%"] == standard &&
                    [text containsString:@"本机负载：偏高"] == (standard || expected == MPShareSchedulingNoCapacity), text);
            require([text containsString:@"调度状态互相矛盾"] == (expected == MPShareSchedulingConflict) &&
                    [text containsString:@"调度状态格式不符"] == (expected == MPShareSchedulingMalformed), text);
            if (expected == MPShareSchedulingConflict || expected == MPShareSchedulingMalformed)
                require(![text containsString:@"最多同时 4 单"] && ![text containsString:@"本机工具最多 3 单"], @"damaged snapshot shown as ordinary");
        }
        for (NSNumber *shift in @[ @(-15.5), @(16) ]) {
            status[@"updated_at"] = @(now + shift.doubleValue);
            put(statusPath, status, 0600);
            text = dump(open());
            require([text containsString:@"当前占用未知"] && [text containsString:@"最后一次记录的占用"] &&
                    ![text containsString:@"已运行"] && ![text containsString:@"理论余量 · CPU"], text);
        }
        NSMutableDictionary *badStatus = [status mutableCopy];
        badStatus[@"updated_at"] = @(now);
        badStatus[@"holds"] = @[ @{ @"member_id": @"m1" } ];
        put(statusPath, badStatus, 0600);
        require([dump(open()) containsString:@"占用记录格式不符"] && ![dump(menu) containsString:@"当前没有外借任务"], @"bad hold shown as free");
        status[@"updated_at"] = @(now);
        put(statusPath, status, 0644);
        require(![[share loadStatus] isLiveAt:now], @"loose status accepted");
        put(statusPath, status, 0600);

        /* 3. Whitelist. Exact ids only. */
        for (NSString *bad in @[ @"", @"*", @"p*", @"p?", @" p1", @"p\n1", @"p​1" ]) {
            reported = nil;
            require(![share allowMember:@"m1" project:bad] && reported && ![share allowMember:bad project:@"p1"], @"bad id accepted");
        }
        require(![fm fileExistsAtPath:policyPath], @"bad id wrote a policy");
        /* Only a single, still-active, explicitly confirmed ID can be trusted. */
        NSString *choice = @"仅允许一名受信任成员调用本机工具";
        NSString *first = @"mb_0123456789ab", *second = @"mb_abc123def456";
        NSDictionary *trusted = @{ @"version": @1, @"mode": @"trusted", @"trusted_member_id": first, @"allow": @[] };
        NSMutableDictionary *catalog = [status mutableCopy];
        catalog[@"members"] = @[ @{ @"id": first, @"name": @"剪辑乙" }, @{ @"id": second, @"name": @"剪辑丙" },
                                  @{ @"id": @"invalid", @"name": @"不可选" } ];
        put(statusPath, catalog, 0600);
        NSMenu *(^choices)(void) = ^{ return find(open(), choice).submenu; };
        NSMenuItem *selected = choices().itemArray.firstObject;
        require(choices().numberOfItems == 2 && [selected.title isEqual:@"剪辑乙（mb_0123456789ab）"] &&
                !find(menu, @"已接入成员可调用本机工具") && !selected.state, @"eligible IDs only");
        answer = NO;
        press(selected);
        require(![fm fileExistsAtPath:policyPath], @"cancel must leave policy missing");
        for (NSString *warning in @[ first, @"剪辑乙", @"仅此人", @"已有权限", @"Codex", @"Claude", @"Antigravity", @"原生工具",
                                     @"执行命令", @"读取和修改本机账户可访问的文件", @"消耗模型额度", @"图片预览",
                                     @"轻量问答", @"无需逐个项目授权", @"本机工具最多 3 单", @"持续有效", @"清空白名单" ])
            require([asked containsString:warning], warning);
        answer = YES;
        asked = nil;
        put(statusPath, status, 0600);
        press(selected);
        require(!asked && ![fm fileExistsAtPath:policyPath] && [reported containsString:@"未更改授权"], @"removed member");
        for (NSNumber *delta in @[ @(-16), @1 ]) {
            catalog[@"updated_at"] = @(now + delta.doubleValue);
            put(statusPath, catalog, 0600);
            require(choices().numberOfItems == 1 && !choices().itemArray.firstObject.enabled, @"no stale member choices");
        }
        catalog[@"updated_at"] = @(now);
        put(statusPath, catalog, 0600);
        BOOL (^confirm)(NSString *, NSString *, NSString *) = share.confirm;
        share.confirm = ^BOOL(NSString *title, NSString *detail, NSString *button) {
            put(statusPath, status, 0600);
            return confirm(title, detail, button);
        };
        press(choices().itemArray.firstObject);
        require(![fm fileExistsAtPath:policyPath] && [reported containsString:@"确认期间"], @"removed while confirming");
        share.confirm = confirm;
        put(statusPath, catalog, 0600);
        press(choices().itemArray.firstObject);
        require([policyJSON() isEqual:trusted] && [[[share loadPolicy] effectiveModeAt:(int64_t)now + 1801] isEqual:@"trusted"],
                @"single trusted member with no expiry");
        NSMenu *bar = [NSMenu new];
        [share appendToMenu:bar];
        text = dump(open());
        require([text isEqual:dump(bar)] && [text containsString:@"算力共享：仅剪辑乙可调用本机工具"] &&
                [text containsString:@"✓剪辑乙（mb_0123456789ab）"] && ![text containsString:@"✓剪辑丙"] &&
                [text containsString:@"受信任成员 · 剪辑乙 · mb_0123456789ab"] && !find(menu, @"添加成员与项目") &&
                [text containsString:@"本机工具最多 3 单，计入总数"] && [text containsString:@"理论余量 · CPU 41% · GPU 13%"], text);
        require(![share allowMember:@"m1" project:@"p1"] && [policyJSON() isEqual:trusted], @"cannot combine trusted and whitelist");
        /* A private, recent status can describe the active grant, never create one. */
        NSMutableDictionary *agent = [catalog mutableCopy];
        [agent addEntriesFromDictionary:@{ @"agent_scheduling": @YES, @"scheduling_member_id": first, @"max_jobs": @6,
                                           @"room_cpu": @0, @"reserve_pct": @30, @"reason": @"负载预警，Agent 自主调度" }];
        put(statusPath, agent, 0600);
        text = dump(open());
        for (NSString *line in @[ @"Agent 自主调度", @"总外借最多 6 单", @"建议为机主预留 CPU 和 GPU 各 30%",
                                  @"参考余量 · CPU 0% · GPU 13%", @"黄灯不限制本机工具", @"CPU 或 GPU 繁忙时由 Agent 判断",
                                  @"严重告警或负载数据过期时暂停接单", @"正在外借 2 / 6 单", @"本机负载：偏高" ])
            require([text containsString:line], text);
        require(![text containsString:@"本机工具最多 3 单"] && ![text containsString:@"最多同时 4 单"] &&
                ![text containsString:@"扣除预留"], text);
        answer = NO;
        press(choices().itemArray.firstObject);
        require([asked containsString:@"查看实时负载"] && [asked containsString:@"总外借最多 6 单"] &&
                ![asked containsString:@"本机工具最多 3 单"], asked);
        press(choices().itemArray.lastObject);
        require(![asked containsString:@"自主调度"] && [asked containsString:@"本机工具最多 3 单"], asked);
        snapshot = [agent mutableCopy];
        [snapshot addEntriesFromDictionary:@{ @"level": @"red", @"reason": @"严重告警，解除并稳定 10 秒后恢复",
                                               @"holds": @[ native, native, native, native, native, native ] }];
        put(statusPath, snapshot, 0600);
        text = dump(open());
        require([text containsString:@"正在外借 6 / 6 单"] && [text containsString:@"严重告警，解除并稳定 10 秒后恢复"], text);
        for (NSDictionary *change in @[ @{ @"scheduling_member_id": second }, @{ @"scheduling_member_id": @"invalid" },
                                        @{ @"agent_scheduling": @NO }, @{ @"agent_scheduling": @1 }, @{ @"max_jobs": @4 },
                                        @{ @"updated_at": @(now - 6.1) }, @{ @"updated_at": @(now + 1) },
                                        @{ @"level": @"unknown" }, @{ @"members": @[] } ]) {
            snapshot = [agent mutableCopy];
            [snapshot addEntriesFromDictionary:change];
            put(statusPath, snapshot, 0600);
            text = dump(open());
            require(![text containsString:@"自主调度"] && ![text containsString:@" / 6 单"] &&
                    ![text containsString:@"参考余量"] && [text containsString:@"暂停接单"], text);
        }
        put(statusPath, agent, 0644);
        require(![dump(open()) containsString:@"自主调度"], @"public snapshot must not confirm scheduling");
        put(statusPath, agent, 0600);
        asked = nil;
        press(find(open(), @"停止新外借"));
        text = dump(open());
        require(!asked && [policyJSON()[@"mode"] isEqual:@"locked"] && ![text containsString:@"自主调度"] &&
                ![text containsString:@" / 6 单"] && [text containsString:@"正在外借 2 单"], text);
        put(statusPath, catalog, 0600);
        answer = YES;
        press(choices().itemArray.firstObject);
        answer = NO;
        press(choices().itemArray.lastObject);
        require([policyJSON() isEqual:trusted] && [asked containsString:second], @"cancel switch");
        answer = YES;
        press(choices().itemArray.lastObject);
        require([policyJSON() isEqual:@{ @"version": @1, @"mode": @"trusted", @"trusted_member_id": second, @"allow": @[] }] &&
                !choices().itemArray.firstObject.state && choices().itemArray.lastObject.state, @"replace previous ID");
        press(find(open(), @"仅轻任务"));
        require([policyJSON() isEqual:@{ @"version": @1, @"mode": @"light", @"allow": @[] }], @"light clears trusted member");
        press(choices().itemArray.firstObject);
        put(statusPath, status, 0600);
        require([dump(open()) containsString:@"受信任成员未确认"] && !find(menu, @"剪辑乙（mb_"), @"no stale name");
        asked = nil;
        press([bar itemWithTitle:@"停止新外借"]);
        require(!asked && [policyJSON() isEqual:@{ @"version": @1, @"mode": @"locked", @"allow": @[] }], @"one-click stop");
        require([share allowMember:@"m1" project:@"p1"] && [share allowMember:@"m1" project:@"p1"] && [share allowMember:@"m9" project:@"/路径/项目 X"], @"add pair");
        require([policyJSON() isEqual:@{ @"version": @1, @"mode": @"locked", @"allow": @[ pair, @{ @"member_id": @"m9", @"project_id": @"/路径/项目 X" } ] }], @"policy shape");
        require(modeOf(policyPath) == 0600 && modeOf(configDir) == 0700, @"policy permissions");

        /* 4. Light, temporary, expiry, stop: through the real menu items. */
        NSArray *saved = policyJSON()[@"allow"];
        press(find(open(), @"仅轻任务"));
        require([policyJSON()[@"mode"] isEqual:@"light"] && [policyJSON()[@"allow"] isEqual:saved] &&
                [dump(open()) containsString:@"扣除预留和在途任务后估算能否开工"], @"light");
        require([dump(menu) containsString:@"CPU 图片预览（最多 3 单）"] && [dump(menu) containsString:@"GPU 图片预览（最多 2 单）"], dump(menu));
        require([dump(menu) containsString:@"m9 · /路径/项目 X（成员已失效）"], dump(menu));
        answer = NO;
        press(find(find(menu, @"临时批准 30 分钟").submenu, @"GPU 图片预览"));
        require([policyJSON()[@"mode"] isEqual:@"light"] && [asked containsString:@"12月15日 12:30（北京时间）"] && [asked containsString:@"m1"], @"cancelled grant");
        require([asked containsString:@"各 20%–30%"] && [asked containsString:@"GPU 图片预览最多 2 单"] && [asked containsString:@"按估算余量开工"], asked);
        answer = YES;
        press(find(find(open(), @"临时批准 30 分钟").submenu, @"GPU 图片预览"));
        NSDictionary *temp = policyJSON()[@"temporary"];
        require([policyJSON()[@"mode"] isEqual:@"gpu"] && [temp isEqual:@{ @"member_id": @"m1", @"project_id": @"p1",
                 @"granted_at": @((int64_t)now), @"expires_at": @((int64_t)now + 1800) }], @"gpu grant");
        text = dump(open());
        if (argc > 1) printf("%s\n", text.UTF8String);
        require([text containsString:@"临时 GPU，12:30 失效（北京时间）"] && [text containsString:@"理论余量 · CPU 41% · GPU 13%"], text);
        put(statusPath, catalog, 0600);
        answer = NO;
        press(choices().itemArray.firstObject);
        require([policyJSON()[@"temporary"] isEqual:temp], @"cancel must preserve temporary grant");
        answer = YES;
        press(choices().itemArray.firstObject);
        require([policyJSON() isEqual:trusted], @"trusted replaces grant, removes whitelist");
        put(statusPath, status, 0600);
        press(find(open(), @"仅轻任务"));
        for (NSDictionary *entry in saved) require([share allowMember:entry[@"member_id"] project:entry[@"project_id"]], @"restore pair");
        press(find(find(open(), @"临时批准 30 分钟").submenu, @"GPU 图片预览"));
        require([policyJSON()[@"mode"] isEqual:@"gpu"] && !policyJSON()[@"trusted_member_id"], @"grant without trusted member");
        open();
        press(find(find(menu, @"临时批准 30 分钟").submenu, @"CPU 图片预览"));
        require([policyJSON()[@"mode"] isEqual:@"cpu"] && [asked containsString:@"CPU 图片预览最多 3 单"], @"cpu replaces gpu");
        now += 1799;
        require([[[share loadPolicy] effectiveModeAt:(int64_t)now] isEqual:@"cpu"], @"expired early");
        now += 1;
        require([[[share loadPolicy] effectiveModeAt:(int64_t)now] isEqual:@"light"] && [dump(open()) containsString:@"算力共享：仅轻任务"], @"did not expire");
        require([share allowMember:@"m2" project:@"p1"] && [policyJSON()[@"mode"] isEqual:@"light"] && !policyJSON()[@"temporary"], @"expired grant rewritten");

        /* The status is half an hour old by now. Nothing new may be granted, everything else still works. */
        NSMenuItem *(^gpuGrant)(void) = ^{ return find(find(open(), @"临时批准 30 分钟").submenu, @"GPU 图片预览"); };
        NSData *(^onDisk)(void) = ^{ return [NSData dataWithContentsOfFile:policyPath]; };
        NSData *untouched = onDisk();
        NSMenuItem *stale = gpuGrant();
        require(!stale.enabled && find(menu, @"SessionMesh 连接不可用，暂不能新批准"), dump(menu));
        asked = reported = nil;
        [share grantTemporary:stale];
        require(!asked && [reported containsString:@"临时批准没有生效"] && [onDisk() isEqual:untouched], @"grant while offline");
        unlink(statusPath.fileSystemRepresentation);
        [share grantTemporary:stale];
        require(!asked && !gpuGrant().enabled && [onDisk() isEqual:untouched], @"grant without any status");
        status[@"updated_at"] = @(now);
        put(statusPath, status, 0600);
        require(gpuGrant().enabled && !find(menu, @"SessionMesh 连接不可用，暂不能新批准"), @"grant is back with the connection");

        /* The answer may take minutes. The member or the connection can be gone by then. */
        NSMutableDictionary *revoked = [status mutableCopy], *late = [status mutableCopy];
        revoked[@"members"] = @[ status[@"members"][1] ];
        late[@"updated_at"] = @(now - 16);
        for (NSDictionary *meanwhile in @[ revoked, late ]) {
            put(statusPath, status, 0600);
            NSMenuItem *item = gpuGrant();
            asked = reported = nil;
            share.confirm = ^BOOL(NSString *title, NSString *detail, NSString *button) {
                put(statusPath, meanwhile, 0600);
                return confirm(title, detail, button);
            };
            press(item);
            require(asked && [reported containsString:@"确认期间"] && [onDisk() isEqual:untouched], @"granted to a member revoked while confirming");
        }
        share.confirm = confirm;
        put(statusPath, revoked, 0600);
        asked = nil;
        [share grantTemporary:stale];
        require(!asked && [onDisk() isEqual:untouched], @"revoked member never reaches the dialog");

        put(statusPath, status, 0600);
        press(find(find(open(), @"临时批准 30 分钟").submenu, @"GPU 图片预览"));
        put(statusPath, late, 0600);                       /* Offline from here on: revoking and locking still work. */
        require(![[share loadStatus] isLiveAt:now], @"offline");
        press(find(find(open(), @"白名单").submenu, @"移出白名单"));
        require([policyJSON()[@"mode"] isEqual:@"light"] && ![policyJSON()[@"allow"] containsObject:pair], @"removing the pair must end its grant");
        NSMenuItem *stop = open().itemArray.lastObject;
        require([stop.title isEqual:@"停止新外借"], @"one-click stop");
        press(stop);
        require([policyJSON()[@"mode"] isEqual:@"locked"] && [policyJSON()[@"allow"] count] == 2 && !policyJSON()[@"temporary"], @"stop");

        /* 5. Anything off locks. */
        NSDictionary *good = @{ @"version": @1, @"mode": @"gpu", @"allow": @[ pair ], @"temporary": @{ @"member_id": @"m1", @"project_id": @"p1",
            @"granted_at": @((int64_t)now), @"expires_at": @((int64_t)now + 1800) } };
        put(policyPath, good, 0600);
        require(![share loadPolicy].problem, @"control policy");
        NSArray *changes = @[ @{ @"version": @2 }, @{ @"version": @YES }, @{ @"version": @"1" }, @{ @"mode": @"open" }, @{ @"mode": @"light" }, @{ @"extra": @1 },
            @{ @"allow": @[] }, @{ @"allow": @[ pair, pair ] }, @{ @"allow": @[ @{ @"member_id": @"*", @"project_id": @"p1" } ] }, @{ @"allow": @"*" },
            @{ @"temporary": NSNull.null }, @{ @"temporary": @{ @"member_id": @"m1", @"project_id": @"p1", @"granted_at": @1, @"expires_at": @99999999999 } } ];
        for (NSDictionary *change in changes) {
            NSMutableDictionary *d = [good mutableCopy];
            [d addEntriesFromDictionary:change];
            put(policyPath, d, 0600);
            require([share loadPolicy].problem && [[[share loadPolicy] effectiveModeAt:(int64_t)now] isEqual:@"locked"], change.description);
        }
        for (NSDictionary *invalid in @[ @{ @"version": @1, @"mode": @"members", @"allow": @[] },
                                         @{ @"version": @1, @"mode": @"trusted", @"allow": @[] },
                                         @{ @"version": @1, @"mode": @"trusted", @"trusted_member_id": first },
                                         @{ @"version": @1, @"mode": @"trusted", @"trusted_member_id": first, @"allow": @[ pair ] },
                                         @{ @"version": @1, @"mode": @"trusted", @"trusted_member_id": first, @"allow": @[], @"temporary": NSNull.null },
                                         @{ @"version": @1, @"mode": @"light", @"trusted_member_id": first, @"allow": @[] } ]) {
            put(policyPath, invalid, 0600);
            require([share loadPolicy].problem && [[share loadPolicy].mode isEqual:@"locked"] && !find(open(), @"停止新外借"),
                    @"invalid trusted policy must lock");
        }
        for (id invalid in @[ @"", @"mb_", @"mb_0123456789AB", @"mb_0123456789az", @"mb_0123456789ab ", @"mb_*",
                              @"mb_0123456789a", @"mb_0123456789abc", NSNull.null, @YES, @[ first, second ] ]) {
            NSMutableDictionary *broken = [trusted mutableCopy];
            broken[@"trusted_member_id"] = invalid;
            put(policyPath, broken, 0600);
            require([share loadPolicy].problem && [[share loadPolicy].mode isEqual:@"locked"], @"invalid trusted member ID");
        }
        put(policyPath, @"{", 0600);
        require([share loadPolicy].problem != nil, @"broken JSON");
        put(policyPath, good, 0644);
        require([share loadPolicy].problem != nil, @"loose mode");
        put(policyPath, good, 0600);
        chmod(configDir.fileSystemRepresentation, 0755);
        require([share loadPolicy].problem != nil, @"loose directory");
        chmod(configDir.fileSystemRepresentation, 0700);
        NSString *hard = [home stringByAppendingPathComponent:@"hard"];
        link(policyPath.fileSystemRepresentation, hard.fileSystemRepresentation);
        require([share loadPolicy].problem != nil, @"hard link");
        unlink(hard.fileSystemRepresentation);

        /* 6. Links are refused on read and replaced, not followed, on write. */
        NSString *victim = [home stringByAppendingPathComponent:@"victim"];
        put(victim, good, 0600);
        NSData *before = [NSData dataWithContentsOfFile:victim];
        unlink(policyPath.fileSystemRepresentation);
        symlink(victim.fileSystemRepresentation, policyPath.fileSystemRepresentation);
        require([[share loadPolicy].problem containsString:@"符号链接"] && [dump(open()) containsString:@"策略文件无效"], @"symlink read");
        [share stopSharing:nil];
        require([[NSData dataWithContentsOfFile:victim] isEqual:before] && [policyJSON()[@"mode"] isEqual:@"locked"] && modeOf(policyPath) == 0600, @"symlink write");
        require([fm destinationOfSymbolicLinkAtPath:[policyPath stringByAppendingString:@".rejected"] error:NULL] != nil, @"rejected copy kept");
        NSString *moved = [home stringByAppendingPathComponent:@"moved"];
        rename(configDir.fileSystemRepresentation, moved.fileSystemRepresentation);
        symlink(moved.fileSystemRepresentation, configDir.fileSystemRepresentation);
        reported = nil;
        [share allowLight:nil];
        require([share loadPolicy].problem && [reported containsString:@"没有切换"], @"directory link followed");
        unlink(configDir.fileSystemRepresentation);
        rename(moved.fileSystemRepresentation, configDir.fileSystemRepresentation);

        /* 7. A reader racing 300 writes only ever sees whole policies, and no temp file is left. */
        __block _Atomic bool done = false;
        __block int torn = 0, reads = 0;
        dispatch_group_t group = dispatch_group_create();
        dispatch_group_async(group, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            while (!done) @autoreleasepool { ++reads; if ([MPSharePolicy parse:[NSData dataWithContentsOfFile:policyPath] ?: NSData.data].problem) ++torn; }
        });
        for (int i = 0; i < 300; ++i) @autoreleasepool { if (i & 1) [share stopSharing:nil]; else [share allowLight:nil]; }
        done = true;
        dispatch_group_wait(group, DISPATCH_TIME_FOREVER);
        require(torn == 0 && reads > 0, @"torn read");
        for (NSString *f in [fm contentsOfDirectoryAtPath:configDir error:NULL]) require(![f hasPrefix:@"."], @"temp file left behind");

        /* 8. The add form, drawn off screen. */
        [NSApplication sharedApplication];
        NSPopUpButton *m = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 106, 360, 26) pullsDown:NO];
        NSPopUpButton *p = [[NSPopUpButton alloc] initWithFrame:NSMakeRect(0, 54, 360, 26) pullsDown:NO];
        NSTextField *e = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 4, 360, 24)];
        NSView *form = [share formFor:[share loadStatus] members:m projects:p exact:e];
        require(m.numberOfItems == 2 && [m.itemArray[1].representedObject isEqual:@"m2"] && [p.selectedItem.representedObject isEqual:@"p1"], @"same names must stay apart");
        if (argc > 1) {
            NSWindow *w = [[NSWindow alloc] initWithContentRect:form.frame styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
            w.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
            NSBox *page = [[NSBox alloc] initWithFrame:form.frame];
            page.boxType = NSBoxCustom;
            page.borderWidth = 0;
            page.fillColor = NSColor.whiteColor;
            page.contentViewMargins = NSZeroSize;
            page.contentView = form;
            w.contentView = page;
            [w setFrameOrigin:NSMakePoint(-20000, -20000)];
            [w orderBack:nil];
            [w displayIfNeeded];
            [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
            NSBitmapImageRep *rep = [page bitmapImageRepForCachingDisplayInRect:page.bounds];
            [page cacheDisplayInRect:page.bounds toBitmapImageRep:rep];
            [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:@(argv[1]) atomically:YES];
        }
        [fm removeItemAtPath:home error:NULL];
        printf("PASS compute sharing (%d concurrent reads)\n", reads);
    }
    return 0;
}

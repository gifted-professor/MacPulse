// The real BTM dump is sometimes unavailable (e.g. a headless session).
// Feed sanitized records to the production parser and the real WAL schema.
#define main app_graph_entry
#import "../v2/native/mp_app_graph.m"
#undef main

static void require(BOOL condition) {
    if (!condition) { fputs("FAIL mp_app_graph BTM parser\n",stderr); exit(1); }
}

@interface MPTestBTMRecord : NSObject <NSCoding>
@end
@implementation MPTestBTMRecord
- (void)encodeWithCoder:(NSCoder *)c {
    [c encodeObject:@65552 forKey:@"type"];
    [c encodeObject:@11 forKey:@"disposition"];
    [c encodeObject:@"GlobalDaemon" forKey:@"name"];
    [c encodeObject:@"16.org.sample.client.daemon" forKey:@"identifier"];
    [c encodeObject:@"/Applications/Example One.app/Contents/MacOS/Daemon" forKey:@"executablePath"];
}
- (instancetype)initWithCoder:(NSCoder *)c { (void)c; return [super init]; }
@end

int main(int argc, const char **argv) {
    @autoreleasepool {
        require(argc==2);
        umask(077);
        fm=NSFileManager.defaultManager;
        home=canonical(@(argv[1]));
        bundleExtensions=@[@"app",@"xpc"];
        MPGraph *g=openGraph(join(home,@"btm.sqlite"),YES);
        [g exec:"INSERT INTO apps VALUES(1,'/Applications/Example One.app','org.sample.client','Sample','',0,1,1);"];
        NSMutableDictionary *signals=[NSMutableDictionary dictionary];
        NSString *input=@" #1:\n     Name: SampleAgent\n"
                        "    Identifier: org.sample.client.login\n"
                        "    URL: file:///Applications/Example%20One.app/Contents/Helpers/Core\n"
                        "    Executable Path: /Applications/Example One.app/Contents/MacOS/App\n"
                        "    Identifier: org.sample.client2\n"
                        "    URL: file:///Applications/Example%20One.app.bak/Contents/helpers/Core\n"
                        "    URL: not a URL\n";
        collectLoginItems(g,signals,input);
        NSArray *items=[g query:@"SELECT item FROM login_items WHERE app_id=1" args:@[]];
        require(g.btm && items.count==3 && [signals[@"sampleagent"] isEqual:@"login_item"]);
        collectLoginItems(g,signals,nil);
        require(!g.btm);

        // Test direct on-disk BTM directory parsing (no sfltool / admin prompt).
        NSString *btmDir = join(home, @"btm-store");
        require([fm createDirectoryAtPath:btmDir withIntermediateDirectories:YES attributes:nil error:nil]);
        NSString *userUUID = @"11111111-2222-3333-4444-555555555555";
        NSDictionary *oldStore = @{
            @"$objects": @[
                @"$null",
                @{@"type": @4, @"name": @"StaleOld", @"bundleIdentifier": @"org.stale.old",
                  @"identifier": @"4.org.stale.old"}
            ]
        };
        NSData *oldData = [NSPropertyListSerialization dataWithPropertyList:oldStore
            format:NSPropertyListXMLFormat_v1_0 options:0 error:nil];
        require(oldData && [oldData writeToFile:join(btmDir, @"BackgroundItems-v9-11111111-2222-3333-4444-555555555555.btm") atomically:YES]);

        NSDictionary *userStore = @{
            @"$objects": @[
                @"$null",
                @"SampleHelper",
                @"org.sample.client.login",
                @"4.org.sample.client.login",
                @"2.org.sample.client",
                @"file:///Applications/Example%20One.app/",
                @{@"NS.relative": @{@"CF$UID": @5}},
                // Enabled login item (type 4)
                @{@"type": @4, @"disposition": @11, @"name": @{@"CF$UID": @1},
                  @"bundleIdentifier": @{@"CF$UID": @2}, @"identifier": @{@"CF$UID": @3},
                  @"container": @{@"CF$UID": @4}},
                // Container-only app (type 2, disp 10 -> disabled) must be skipped
                @{@"type": @2, @"disposition": @10, @"name": @"DisabledApp",
                  @"bundleIdentifier": @"org.disabled.app", @"identifier": @"2.org.disabled.app"},
                // Enabled Open-at-Login app (type 2, disp 11) must be included
                @{@"type": @2, @"disposition": @11, @"name": @"OpenAtLoginApp",
                  @"bundleIdentifier": @"org.sample.client", @"identifier": @"2.org.sample.client",
                  @"url": @{@"CF$UID": @6}},
                // Developer group (type 0x20) & Spotlight importer (type 0x40) must be skipped
                @{@"type": @32, @"name": @"Unknown Developer", @"identifier": @"Unknown Developer"},
                @{@"type": @64, @"name": @"Importer", @"bundleIdentifier": @"org.sample.client.mdimporter",
                  @"identifier": @"64.org.sample.client.mdimporter"},
                // Self-referential cyclic CF$UID must terminate safely
                @{@"CF$UID": @12},
                @{@"type": @4, @"name": @{@"CF$UID": @12}, @"identifier": @{@"CF$UID": @12}}
            ]
        };
        NSData *userData = [NSPropertyListSerialization dataWithPropertyList:userStore
            format:NSPropertyListXMLFormat_v1_0 options:0 error:nil];
        require(userData && [userData writeToFile:join(btmDir, @"BackgroundItems-v18-11111111-2222-3333-4444-555555555555.btm") atomically:YES]);

        // Another user's BTM store must be ignored.
        NSDictionary *otherUser = @{
            @"$objects": @[
                @"$null",
                @{@"type": @4, @"name": @"ForeignUserItem", @"bundleIdentifier": @"org.foreign.item",
                  @"identifier": @"4.org.foreign.item"}
            ]
        };
        NSData *otherData = [NSPropertyListSerialization dataWithPropertyList:otherUser
            format:NSPropertyListXMLFormat_v1_0 options:0 error:nil];
        require(otherData && [otherData writeToFile:join(btmDir, @"BackgroundItems-v18-99999999-9999-9999-9999-999999999999.btm") atomically:YES]);

        // System/global daemon store (UID -2) encoded as a genuine binary NSKeyedArchiver plist
        // to exercise the binary-to-XML CFKeyedArchiverUID conversion path.
        NSData *globalData = [NSKeyedArchiver archivedDataWithRootObject:[MPTestBTMRecord new]
                                                   requiringSecureCoding:NO error:nil];
        require(globalData && [globalData writeToFile:join(btmDir, @"BackgroundItems-v18-FFFFEEEE-DDDD-CCCC-BBBB-AAAAFFFFFFFE.btm") atomically:YES]);

        BOOL avail = NO;
        NSString *parsed = readBTMDirectory(btmDir, userUUID, &avail);
        require(avail && parsed.length > 0);
        require([parsed containsString:@"Name: SampleHelper\n"]);
        require([parsed containsString:@"Identifier: org.sample.client.login\n"]);
        require([parsed containsString:@"Parent Identifier: org.sample.client\n"]);
        require([parsed containsString:@"Name: OpenAtLoginApp\n"]);
        require([parsed containsString:@"Executable Path: /Applications/Example One.app/Contents/MacOS/Daemon\n"]);
        require(![parsed containsString:@"StaleOld"]);
        require(![parsed containsString:@"DisabledApp"]);
        require(![parsed containsString:@"ForeignUserItem"]);
        require(![parsed containsString:@"Importer"]);

        // Missing directory, empty/nil userUUID, and symlinked BTM store must fail closed.
        BOOL missingAvail = YES;
        require(readBTMDirectory(join(home, @"no-such-btm"), userUUID, &missingAvail) == nil && !missingAvail);
        BOOL nilUuidAvail = YES;
        require(readBTMDirectory(btmDir, nil, &nilUuidAvail) == nil && !nilUuidAvail);
        BOOL emptyUuidAvail = YES;
        require(readBTMDirectory(btmDir, @"", &emptyUuidAvail) == nil && !emptyUuidAvail);
        require([fm createSymbolicLinkAtPath:join(btmDir, @"BackgroundItems-v18-FFFFEEEE-DDDD-CCCC-BBBB-AAAA00000000.btm")
                         withDestinationPath:join(btmDir, @"BackgroundItems-v18-FFFFEEEE-DDDD-CCCC-BBBB-AAAAFFFFFFFE.btm")
                                       error:nil]);
        BOOL symAvail = YES;
        require(readBTMDirectory(btmDir, userUUID, &symAvail) == nil && !symAvail);

        // Excluded Spotlight paths must be filtered before addBundle().
        require(excludedSpotlightPath(join(home, @"Desktop/Foo.app")));
        require(excludedSpotlightPath(join(home, @"Documents/Foo.app")));
        require(excludedSpotlightPath(join(home, @"Downloads/Foo.app")));
        require(excludedSpotlightPath(join(home, @"Library/Mobile Documents/com~apple~CloudDocs/Foo.app")));
        require(excludedSpotlightPath(join(home, @"Library/CloudStorage/Drive/Foo.app")));
        require(excludedSpotlightPath(@"/Volumes/Backup/Foo.app"));
        require(excludedSpotlightPath(@"/Users/test/Backups/Foo.app"));
        require(excludedSpotlightPath(@"/Users/test/Library/Developer/Xcode/DerivedData/X/Foo.app"));
        require(excludedSpotlightPath(@"/Users/test/.Trash/Foo.app"));
        require(excludedSpotlightPath(@"/Volumes/Ext/.Trashes/501/Foo.app"));
        require(excludedSpotlightPath([@"/System/Volumes/Data" stringByAppendingString:join(home, @"Documents/Foo.app")]));
        require(!excludedSpotlightPath(@"/Applications/Safari.app"));
        require(!excludedSpotlightPath(@"/System/Applications/Notes.app"));
        require(!excludedSpotlightPath(join(home, @"Applications/My.app")));

        // Darwin root alias normalization for databasePath().
        require([normalizeDarwinRootAlias(@"/tmp/a.sqlite") isEqual:@"/private/tmp/a.sqlite"]);
        require([normalizeDarwinRootAlias(@"/TMP/a.sqlite") isEqual:@"/private/tmp/a.sqlite"]);
        require([normalizeDarwinRootAlias(@"/var/folders/x/a.sqlite") isEqual:@"/private/var/folders/x/a.sqlite"]);
        require([normalizeDarwinRootAlias(@"/ETC/foo") isEqual:@"/private/etc/foo"]);
        require([normalizeDarwinRootAlias(@"/tmp2/a.sqlite") isEqual:@"/tmp2/a.sqlite"]);
        require([normalizeDarwinRootAlias(@"/private/tmp/a.sqlite") isEqual:@"/private/tmp/a.sqlite"]);

        // plist() must clear stale errno on empty or malformed plist files.
        NSString *emptyPlist = join(home, @"empty.plist");
        NSString *badPlist = join(home, @"bad.plist");
        require([NSData.data writeToFile:emptyPlist atomically:YES]);
        require([[@"not plist" dataUsingEncoding:NSUTF8StringEncoding] writeToFile:badPlist atomically:YES]);
        errno = EACCES;
        require(plist(emptyPlist) == nil && errno == 0);
        errno = EPERM;
        require(plist(badPlist) == nil && errno == 0);

        // PrivilegedHelperTools nested program path must normalize to direct child in footprint().
        require([normalizePrivilegedHelper(@"/Library/PrivilegedHelperTools/com.vendor.helper.bundle/Contents/MacOS/helper")
                 isEqual:@"/Library/PrivilegedHelperTools/com.vendor.helper.bundle"]);
        require([normalizePrivilegedHelper(@"/Library/PrivilegedHelperTools/com.vendor.helper")
                 isEqual:@"/Library/PrivilegedHelperTools/com.vendor.helper"]);
        require(normalizePrivilegedHelper(@"/Library/PrivilegedHelperTools/") == nil);
        [g exec:"INSERT INTO launchd VALUES('/Library/LaunchDaemons/org.sample.client.plist','org.sample.client',"
                "'/Library/PrivilegedHelperTools/org.sample.helper.bundle/Contents/MacOS/helper',1);"];
        NSDictionary *fp = footprint(g, @"/Applications/Example One.app");
        NSSet *rootComponents = [NSSet setWithArray:fp[@"root_components"]];
        require([rootComponents containsObject:@"/Library/LaunchDaemons/org.sample.client.plist"]);
        require([rootComponents containsObject:@"/Library/PrivilegedHelperTools/org.sample.helper.bundle"]);
        require(![rootComponents containsObject:@"/Library/PrivilegedHelperTools/org.sample.helper.bundle/Contents/MacOS/helper"]);

        [g exec:"COMMIT"];
        puts("PASS mp_app_graph BTM: identifier, URL, executable, boundary, direct store, unavailable dump, spotlight scope, helper normalization");
    }
    return 0;
}

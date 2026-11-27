// macOS harness for the clone App Group isolation in RuStoreCompat.m (container redirect, RSCloneDefaults,
// two processes writing one suite, refcounts). Includes the shim source so its static globals and hooks
// can be driven directly; "iOS" group containers are a temp folder. From ios/compat-shim:
//   xcrun clang -fobjc-arc -O1 -Wall -fsanitize=address tests/clone-groups-harness.m fishhook.c \
//     -framework Foundation -framework Security -framework UserNotifications -o /tmp/clone-groups && /tmp/clone-groups
// Prints PASS (exit 0) or the failing checks.
#include "../RuStoreCompat.m"

void RSTelemetryStart(NSString *originalBundleID) { (void)originalBundleID; }

static NSString *gBase;
static int gFailures;
#define CHECK(cond, ...) do { if (!(cond)) { gFailures++; NSLog(@"FAIL line %d: %@", __LINE__, [NSString stringWithFormat:__VA_ARGS__]); } } while (0)

static NSURL *fake_container(id self, SEL _cmd, NSString *group) {
    if (![group isEqualToString:@"group.real"]) return nil;
    return [NSURL fileURLWithPath:[gBase stringByAppendingPathComponent:@"group.real"] isDirectory:YES];
}

static void setup(NSString *base, NSString *cloneID) {
    gBase = base;
    gRealGroups = @[@"group.real"];
    gPrimaryGroup = @"group.real";
    gCloneID = cloneID;
    orig_containerURL = fake_container; // the constructor swizzled the real one; point "iOS" at a temp dir
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        RSSwizzle(NSUserDefaults.class, @selector(initWithSuiteName:), (IMP)rs_initWithSuite, &orig_initWithSuite);
    });
}

@interface AppDefaults : NSUserDefaults
@end
@implementation AppDefaults
@end

static int child(NSString *base, NSString *cloneID, NSString *prefix, int n) {
    setup(base, cloneID);
    NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:@"group.com.vk.shared"];
    for (int i = 0; i < n; i++) {
        @autoreleasepool { [d setInteger:i forKey:[NSString stringWithFormat:@"%@%d", prefix, i]]; }
    }
    [d synchronize];
    return 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 5) return child(@(argv[1]), @(argv[2]), @(argv[3]), atoi(argv[4]));
        NSString *base = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSUUID UUID].UUIDString];
        [NSFileManager.defaultManager createDirectoryAtPath:[base stringByAppendingPathComponent:@"group.real"]
                                withIntermediateDirectories:YES attributes:nil error:NULL];

        // --- non-clone (original) mode: unchanged behaviour ---
        setup(base, nil);
        NSURL *u = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:@"group.com.vk.shared"];
        CHECK([u.path isEqualToString:[base stringByAppendingPathComponent:@"group.real"]], @"original maps to root: %@", u.path);
        NSUserDefaults *od = [[NSUserDefaults alloc] initWithSuiteName:@"group.com.vk.shared"];
        CHECK(![od isKindOfClass:RSCloneDefaults.class], @"original gets cfprefsd defaults");

        // --- clone mode ---
        setup(base, @"com.test.app.c2");
        NSString *root = [base stringByAppendingPathComponent:@"group.real/RuStoreClone/com.test.app.c2"];
        for (NSString *g in @[@"group.com.vk.shared", @"group.real", @"group.other"]) {
            NSURL *c = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:g];
            CHECK([c.path isEqualToString:root], @"clone container for %@: %@", g, c.path);
        }
        BOOL dir = NO;
        CHECK([NSFileManager.defaultManager fileExistsAtPath:[root stringByAppendingPathComponent:@"Library/Preferences"] isDirectory:&dir] && dir, @"prefs dir");

        NSUserDefaults *d = [[NSUserDefaults alloc] initWithSuiteName:@"group.com.vk.shared"];
        CHECK([d isKindOfClass:RSCloneDefaults.class], @"clone gets RSCloneDefaults: %@", d);
        NSUserDefaults *d2 = [[NSUserDefaults alloc] initWithSuiteName:@"group.com.vk.shared"];
        CHECK(d == d2, @"same store per suite");
        CHECK(![[[NSUserDefaults alloc] initWithSuiteName:@"com.not.group"] isKindOfClass:RSCloneDefaults.class], @"non-group suite untouched");
        CHECK(![NSUserDefaults.standardUserDefaults isKindOfClass:RSCloneDefaults.class], @"standard untouched");
        NSUserDefaults *sub = [[AppDefaults alloc] initWithSuiteName:@"group.com.vk.shared"];
        CHECK([sub isKindOfClass:AppDefaults.class], @"subclass keeps its class: %@", sub.class);

        __block int notes = 0;
        id obs = [NSNotificationCenter.defaultCenter addObserverForName:NSUserDefaultsDidChangeNotification object:d queue:nil
                                                             usingBlock:^(NSNotification *n) { notes++; }];
        [d setObject:@"hello" forKey:@"s"];
        [d setInteger:42 forKey:@"i"];
        [d setBool:YES forKey:@"b"];
        [d setDouble:1.5 forKey:@"f"];
        [d setObject:@[@"a", @"b"] forKey:@"arr"];
        [d setObject:[NSMutableDictionary dictionaryWithObject:@1 forKey:@"k"] forKey:@"dict"];
        [d setURL:[NSURL URLWithString:@"https://example.com/x"] forKey:@"url"];
        [d setObject:[NSObject new] forKey:@"bad"]; // dropped
        [d registerDefaults:@{@"reg": @"r", @"s": @"shadowed"}];
        CHECK(notes == 7, @"notifications %d", notes);
        [NSNotificationCenter.defaultCenter removeObserver:obs];
        CHECK([[d stringForKey:@"s"] isEqual:@"hello"], @"string");
        CHECK([d integerForKey:@"i"] == 42 && [[d stringForKey:@"i"] isEqual:@"42"], @"int");
        CHECK([d boolForKey:@"b"] && [d doubleForKey:@"f"] == 1.5 && [d floatForKey:@"f"] == 1.5f, @"bool/double");
        CHECK([[d stringArrayForKey:@"arr"] isEqual:(@[@"a", @"b"])], @"string array");
        CHECK([[d dictionaryForKey:@"dict"] isEqual:@{@"k": @1}] && ![[d dictionaryForKey:@"dict"] isKindOfClass:NSMutableDictionary.class], @"dict immutable");
        CHECK([[d URLForKey:@"url"].absoluteString isEqual:@"https://example.com/x"], @"url %@", [d URLForKey:@"url"]);
        CHECK([d objectForKey:@"bad"] == nil, @"non-plist dropped");
        CHECK([[d stringForKey:@"reg"] isEqual:@"r"], @"registered");
        CHECK([[d valueForKey:@"s"] isEqual:@"hello"], @"kvc");
        CHECK([d.dictionaryRepresentation[@"s"] isEqual:@"hello"] && [d.dictionaryRepresentation[@"reg"] isEqual:@"r"], @"dictrep");
        CHECK([d synchronize], @"sync");
        NSString *plist = [root stringByAppendingPathComponent:@"Library/Preferences/group.com.vk.shared.plist"];
        NSDictionary *onDisk = [NSDictionary dictionaryWithContentsOfFile:plist];
        CHECK([onDisk[@"s"] isEqual:@"hello"] && onDisk[@"reg"] == nil, @"on disk: %@", onDisk);
        CHECK(![NSFileManager.defaultManager fileExistsAtPath:[base stringByAppendingPathComponent:@"group.real/Library/Preferences/group.com.vk.shared.plist"]], @"root prefs untouched");
        [d removeObjectForKey:@"s"];
        CHECK([[d stringForKey:@"s"] isEqual:@"shadowed"], @"removed falls back to registered");

        // Async flush without synchronize lands shortly.
        [d setObject:@"later" forKey:@"async"];
        usleep(200 * 1000);
        CHECK([[NSDictionary dictionaryWithContentsOfFile:plist][@"async"] isEqual:@"later"], @"async flush");

        // Another process (an extension of this clone) writes; we see it without synchronize.
        NSString *exe = @(argv[0]);
        NSTask *t = [NSTask launchedTaskWithLaunchPath:exe arguments:@[base, @"com.test.app.c2", @"ext", @"1"]];
        [t waitUntilExit];
        CHECK([d integerForKey:@"ext0"] == 0 && [d objectForKey:@"ext0"] != nil, @"sees other process write");

        // Two processes hammering different keys concurrently: nothing lost.
        int n = 300;
        NSTask *a = [NSTask launchedTaskWithLaunchPath:exe arguments:@[base, @"com.test.app.c2", @"A", @(n).stringValue]];
        NSTask *b = [NSTask launchedTaskWithLaunchPath:exe arguments:@[base, @"com.test.app.c2", @"B", @(n).stringValue]];
        for (int i = 0; i < n; i++) @autoreleasepool { [d setInteger:i forKey:[NSString stringWithFormat:@"P%d", i]]; }
        [d synchronize];
        [a waitUntilExit]; [b waitUntilExit];
        NSDictionary *final = [NSDictionary dictionaryWithContentsOfFile:plist];
        int missing = 0;
        for (NSString *p in @[@"A", @"B", @"P"]) for (int i = 0; i < n; i++)
            if (![final[[NSString stringWithFormat:@"%@%d", p, i]] isEqual:@(i)]) missing++;
        CHECK(missing == 0, @"concurrent writes lost %d", missing);
        CHECK([[d stringForKey:@"async"] isEqual:@"later"], @"earlier keys kept");

        // A second clone (its own process) is isolated from the first.
        NSTask *c3 = [NSTask launchedTaskWithLaunchPath:exe arguments:@[base, @"com.test.app.c3", @"C3_", @"1"]];
        [c3 waitUntilExit];
        NSDictionary *c3disk = [NSDictionary dictionaryWithContentsOfFile:[base stringByAppendingPathComponent:@"group.real/RuStoreClone/com.test.app.c3/Library/Preferences/group.com.vk.shared.plist"]];
        CHECK([c3disk[@"C3_0"] isEqual:@0] && c3disk.count == 1, @"c3 own store %@", c3disk);
        CHECK([d objectForKey:@"C3_0"] == nil, @"c2 does not see c3");

        // Many inits: refcounts stay balanced (would crash / over-release otherwise).
        gCloneID = @"com.test.app.c2";
        for (int i = 0; i < 20000; i++) @autoreleasepool {
            NSUserDefaults *x = [[NSUserDefaults alloc] initWithSuiteName:@"group.com.vk.shared"];
            (void)[x objectForKey:@"i"];
        }
        CHECK([d integerForKey:@"i"] == 42, @"store alive after many inits");

        NSLog(@"%@ (%d failures) base=%@", gFailures == 0 ? @"PASS" : @"FAILED", gFailures, base);
        return gFailures == 0 ? 0 : 1;
    }
}

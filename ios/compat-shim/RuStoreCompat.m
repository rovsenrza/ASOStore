// RuStoreCompat — launch-compatibility shim for re-signed apps (Ru App Store).
//
// When we re-sign a customer-provided IPA for one device, the app keeps its own
// code but receives a new identity: bundle ID com.ruappstore.tg…, one App Group
// (group.com.ruappstore.tg…) and keychain groups under our team. The app's own
// code still asks iOS for the vendor's original App Group and team-prefixed
// keychain groups, which this signature does not own. iOS returns nil / an
// errSecMissingEntitlement, and the app terminates right after its launch screen.
//
// This dylib, injected at signing time, repairs those three calls so the app
// uses the identity it was actually granted. It only ever falls back: when the
// real call already works (the app's own sideload fix handled it, or the group
// is genuinely ours) it changes nothing. No ads. Its only network use is the launch
// report in RSTelemetry.m: whether the app opened, crashed or quit at launch, sent to
// ruappstore.com with technical facts only (bundle IDs, versions, device model).
//
// It reads what iOS granted from the app's own entitlements, so it needs no
// knowledge of any specific app and works for every future one the same way.
//
// For apps whose servers check who is calling (Yandex sign-in refuses to send an
// SMS to an unknown app), the signer may also record the vendor's original bundle
// ID in Info.plist (RuStoreOriginalBundleIdentifier). The app's own main-bundle
// lookups then answer with that ID. iOS itself still sees our real signature.
//
// A CLONE (a second copy of an app under bundle ID "<signing id>.c<N>", marked by the Info.plist
// key RuStoreKeychainGroup in the app and every .appex) is signed with the ORIGINAL's profiles,
// so it holds the original's real App Group, shared with the original on the same phone. There
// the shim keeps the clone's group data apart: every group container lookup answers
// "<real group container>/RuStoreClone/<clone id>/", and group-suite NSUserDefaults are a
// file-backed store in that folder (RSCloneDefaults), shared by the clone and its own extensions
// only. See "Clones" below. Without the key nothing of this runs.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <Security/Security.h>
#import <UserNotifications/UserNotifications.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <sys/file.h>
#import <sys/stat.h>
#import <fcntl.h>
#import <unistd.h>
#import "fishhook.h"

void RSTelemetryStart(NSString *originalBundleID);

static NSArray<NSString *> *gRealGroups;      // App Groups this signature actually holds.
static NSString *gPrimaryGroup;               // The one we map missing groups to.
static NSString *gTeamPrefix;                 // "<TEAMID>." from application-identifier.
static NSSet<NSString *> *gKeychainGroups;    // Keychain groups this signature literally holds.
static NSString *gOriginalBundleID;           // Vendor's bundle ID, when the signer recorded it.
static NSBundle *gMainBundle;
static NSDictionary *gSpoofedInfo;
static BOOL gIsVK;                            // ВКонтакте process: suppress keychain biometry prompts.
static NSString *gCloneID;                    // Clone app bundle ID (from RuStoreKeychainGroup); nil = not a clone.

static void RSLog(NSString *format, ...) {
#ifdef RUSTORE_COMPAT_DEBUG
    // Also kept in the app's Library/Caches/RuStoreCompat.log, readable over USB without the system log.
    static FILE *file;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/RuStoreCompat.log"];
        file = fopen(path.fileSystemRepresentation, "a");
    });
    va_list args; va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[RuStoreCompat] %@", line);
    if (file != NULL) {
        @synchronized (NSFileManager.class) {
            fprintf(file, "%.3f %s\n", CFAbsoluteTimeGetCurrent(), line.UTF8String);
            fflush(file);
        }
    }
#else
    (void)format;
#endif
}

#pragma mark - Reading our own granted entitlements

// SecTaskCopyValueForEntitlement is not in the public iOS SDK, so resolve it at
// runtime rather than link against it.
static id RSEntitlement(NSString *key) {
    typedef struct __SecTask *SecTaskRef;
    static SecTaskRef (*createFromSelf)(CFAllocatorRef);
    static CFTypeRef (*copyValue)(SecTaskRef, CFStringRef, CFErrorRef *);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        createFromSelf = dlsym(RTLD_DEFAULT, "SecTaskCreateFromSelf");
        copyValue = dlsym(RTLD_DEFAULT, "SecTaskCopyValueForEntitlement");
    });
    if (!createFromSelf || !copyValue) return nil;
    SecTaskRef task = createFromSelf(NULL);
    if (!task) return nil;
    id value = CFBridgingRelease(copyValue(task, (__bridge CFStringRef)key, NULL));
    CFRelease(task);
    return value;
}

#pragma mark - App Group container

static NSURL *(*orig_containerURL)(id, SEL, NSString *);

// A signature that holds no App Group at all (its team could not be given one) must still
// launch: a missing group gets a folder inside the app's own container, laid out like a real
// group container. Nothing is shared with the app's extensions then, but the app opens.
static NSURL *RSPrivateGroupContainer(NSString *group) {
    NSString *name = [group stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:[@"Library/RuStoreGroups" stringByAppendingPathComponent:name]];
    static NSMutableSet<NSString *> *prepared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ prepared = [NSMutableSet set]; });
    @synchronized (prepared) {
        if (![prepared containsObject:path]) {
            for (NSString *sub in @[@"Library/Caches", @"Library/Preferences", @"Library/Application Support"]) {
                [NSFileManager.defaultManager createDirectoryAtPath:[path stringByAppendingPathComponent:sub]
                                        withIntermediateDirectories:YES attributes:nil error:NULL];
            }
            [prepared addObject:path];
        }
    }
    return [NSURL fileURLWithPath:path isDirectory:YES];
}

// Is this URL a directory we can actually write into? iOS 13–25 returns nil for a group the
// signature does not hold, but iOS 26/27 hands back a NON-nil URL that points nowhere writable
// (the per-process container was never created for an unentitled group). Trusting that URL makes
// the app's own `try! Realm(...)` / database open throw — the АЗС Газпромнефть (BakBonus) and
// similar launch crashes. Probe once per path so a repeated lookup costs nothing.
static BOOL RSUsableContainer(NSURL *url) {
    if (url == nil) return NO;
    NSString *path = url.path;
    if (path.length == 0) return NO;
    static NSMutableSet<NSString *> *good;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ good = [NSMutableSet set]; });
    @synchronized (good) {
        if ([good containsObject:path]) return YES;
    }
    NSFileManager *fm = NSFileManager.defaultManager;
    if (![fm createDirectoryAtPath:path withIntermediateDirectories:YES attributes:nil error:NULL]) {
        return NO;
    }
    NSString *probe = [path stringByAppendingPathComponent:@".rustore-probe"];
    if (![[NSData data] writeToFile:probe atomically:YES]) {
        return NO;
    }
    [fm removeItemAtPath:probe error:NULL];
    @synchronized (good) { [good addObject:path]; }
    return YES;
}

#pragma mark - Clones: their own corner of the original's App Group

// A clone holds the original's real App Group (it is signed with the original's profiles), and
// the original app on the same phone writes into the root of that same container. So a clone
// never gets the root: every group it asks for, the vendor's or the real one, answers
// "<real group container>/RuStoreClone/<clone id>/". The clone id is the clone app's bundle ID,
// the same in the app and in each of its extensions, so they all land in one folder and still
// share data with each other — but not with the original, nor with another clone.
// A group the signature holds maps to its own container; any other to the primary one.
// Returns nil when no real group container is usable (the caller then falls back to a private
// folder inside the process, which is isolated too, only not shared with the extensions).
static NSString *RSCloneRootPath(NSString *group) {
    NSString *real = [gRealGroups containsObject:group] ? group : gPrimaryGroup;
    if (real == nil || gCloneID == nil || orig_containerURL == NULL) return nil;
    static NSMutableDictionary<NSString *, NSString *> *roots;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ roots = [NSMutableDictionary dictionary]; });
    @synchronized (roots) {
        NSString *cached = roots[real];
        if (cached != nil) return cached;
    }
    NSURL *base = orig_containerURL(NSFileManager.defaultManager,
                                    @selector(containerURLForSecurityApplicationGroupIdentifier:), real);
    if (!RSUsableContainer(base)) return nil;
    NSString *root = [[base.path stringByAppendingPathComponent:@"RuStoreClone"] stringByAppendingPathComponent:gCloneID];
    NSFileManager *fm = NSFileManager.defaultManager;
    // mkdir -p; an existing folder is fine (the other bundle of this clone may have made it).
    for (NSString *sub in @[@"Library/Caches", @"Library/Preferences", @"Library/Application Support"]) {
        [fm createDirectoryAtPath:[root stringByAppendingPathComponent:sub] withIntermediateDirectories:YES attributes:nil error:NULL];
    }
    BOOL isDir = NO;
    if (![fm fileExistsAtPath:root isDirectory:&isDir] || !isDir) return nil;
    @synchronized (roots) { roots[real] = root; }
    return root;
}

// Give the app's own code a working container for whatever App Group id it asks for, read from
// the identity it was actually granted — so no per-user App Group has to be created at Apple
// (the portal step is not needed). This is diyorde's own method (sideloadFixerLol.dylib hooks the
// same call and returns a folder in the app's sandbox): the app launches and its own login /
// database work. The one case we must not break is a group genuinely ours (a real provisioned
// group, where iOS returns the true shared container that the app's extensions signed the same way
// also see) — that is returned untouched.
static NSURL *rs_containerURL(id self, SEL _cmd, NSString *group) {
    if (group == nil) return orig_containerURL(self, _cmd, group);
    if (gCloneID != nil) {
        // A clone: never the shared root, which belongs to the original (see RSCloneRootPath).
        NSString *root = RSCloneRootPath(group);
        NSURL *clone = root != nil ? [NSURL fileURLWithPath:root isDirectory:YES] : RSPrivateGroupContainer(group);
        RSLog(@"clone container for %@ -> %@", group, clone.path);
        return clone;
    }
    NSURL *url = orig_containerURL(self, _cmd, group);
    // Genuinely ours: the OS answer is the real shared container (or a real nil). Trust it.
    if ([gRealGroups containsObject:group]) return url;
    // A foreign / vendor-original group. Only hand back the OS result when it is a container we can
    // actually use; otherwise it is the iOS 26/27 non-nil-but-dead URL that would crash the app.
    if (RSUsableContainer(url)) return url;
    // Map to our one real group's container when we hold one — that container IS shared with the
    // app's extensions, so this preserves app↔extension sharing wherever a group is provisioned.
    if (gPrimaryGroup != nil && ![gPrimaryGroup isEqualToString:group]) {
        NSURL *mapped = orig_containerURL(self, _cmd, gPrimaryGroup);
        if (RSUsableContainer(mapped)) {
            RSLog(@"container for %@ -> primary %@", group, mapped.path);
            return mapped;
        }
    }
    // No usable provisioned group at all: give a private writable folder under the app, laid out
    // like a real group container, so the app still launches (diyorde-style). Extensions get their
    // own; data is not shared with them until a real group is provisioned, but nothing crashes.
    NSURL *local = RSPrivateGroupContainer(group);
    RSLog(@"container for %@ -> private %@", group, local.path);
    return local;
}

#pragma mark - Shared NSUserDefaults suite

static id (*orig_initWithSuite)(id, SEL, NSString *);

// A clone's group suites. cfprefsd keeps a group suite at "<group container>/Library/Preferences/
// <suite>.plist" and cannot be pointed at a subfolder, so the clone's would be the original's.
// This store keeps them at "<clone folder>/Library/Preferences/<suite>.plist" instead: a binary
// plist that the clone app and its extensions (separate processes) both read and write.
//   - Writes: the change is kept in memory at once, then written under an exclusive flock on
//     "<plist>.lock": the file is re-read, only this process's changed keys are applied, and the
//     result replaces the file atomically (rename). Two processes writing different keys keep both.
//     The app writes on a background queue right after the change (a burst is one write); an
//     extension, which may be killed as soon as it finishes, writes before the setter returns.
//     -synchronize and going to the background write at once too.
//   - Reads: every read stats the file; a different inode/size/mtime (the other process wrote)
//     reloads it, keeping this process's still unwritten changes on top.
//   - Setting or removing posts NSUserDefaultsDidChangeNotification (object: this store) in-process.
// Limits, deliberately not covered:
//   - KVO on a key (addObserver:forKeyPath:, SwiftUI @AppStorage(store:), Combine publisher(for:))
//     is not driven by this store; NSUserDefaults' own observing still watches cfprefsd.
//   - The CFPreferences C API (CFPreferencesCopyAppValue with a group domain) and any direct cfprefsd
//     use bypass this class and still reach the original's group preferences.
//   - registerDefaults: applies to this suite in this process only; no other process sees it, as with
//     NSUserDefaults. Reads that miss fall back to the global domain only for "Apple…" keys
//     (AppleLanguages, AppleLocale); NSArgumentDomain is not consulted.
//   - addSuiteNamed:, volatile domains and the other domain-level calls go to the plain
//     NSUserDefaults this object was initialised as (the app's own standard preferences).
//   - A non-property-list value is dropped with a log line instead of raising.
//   - An app's own NSUserDefaults subclass initialised with a group suite gets a suite private to
//     its process (isolated, but not shared with the extensions): it must receive its own class back.
typedef struct { BOOL exists; dev_t dev; ino_t ino; off_t size; struct timespec mtime; } RSFileStamp;

static RSFileStamp RSStampOf(NSString *path) {
    RSFileStamp s = {0};
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) == 0) {
        s.exists = YES; s.dev = st.st_dev; s.ino = st.st_ino; s.size = st.st_size; s.mtime = st.st_mtimespec;
    }
    return s;
}

static BOOL RSStampEqual(RSFileStamp a, RSFileStamp b) {
    return a.exists == b.exists && a.dev == b.dev && a.ino == b.ino && a.size == b.size
        && a.mtime.tv_sec == b.mtime.tv_sec && a.mtime.tv_nsec == b.mtime.tv_nsec;
}

// An immutable deep copy, or nil when the value is not a property list (which could not be stored).
static id RSPlistCopy(id value) {
    if (value == nil) return nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:@{@"v": value}
                                                              format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
    if (data == nil) return nil;
    NSDictionary *box = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL];
    return [box isKindOfClass:NSDictionary.class] ? box[@"v"] : nil;
}

__attribute__((visibility("hidden")))
@interface RSCloneDefaults : NSUserDefaults
- (instancetype)initWithCloneSuite:(NSString *)suite path:(NSString *)path;
@end

@implementation RSCloneDefaults {
    NSString *_suite;
    NSString *_path;
    NSString *_lockPath;
    dispatch_queue_t _queue;               // guards everything below
    NSMutableDictionary *_values;          // the file as last read, plus this process's unwritten changes
    NSMutableDictionary *_registered;
    NSMutableSet<NSString *> *_dirtyKeys;  // changed here, not yet written
    BOOL _replaceAll;                      // setPersistentDomain / removePersistentDomain pending
    BOOL _flushScheduled;
    BOOL _writeThrough;
    RSFileStamp _stamp;
}

- (instancetype)initWithCloneSuite:(NSString *)suite path:(NSString *)path {
    // -init initialises a plain standard instance (it reaches initWithSuiteName: with nil, which the
    // swizzle passes through). Only the methods below decide what this suite holds.
    self = [super init];
    if (self == nil || ![self isKindOfClass:RSCloneDefaults.class]) return nil;
    _suite = [suite copy];
    _path = [path copy];
    _lockPath = [path stringByAppendingString:@".lock"];
    _queue = dispatch_queue_create("com.ruappstore.compat.clone-defaults", DISPATCH_QUEUE_SERIAL);
    _values = [NSMutableDictionary dictionary];
    _registered = [NSMutableDictionary dictionary];
    _dirtyKeys = [NSMutableSet set];
    _writeThrough = [NSBundle.mainBundle.bundlePath.pathExtension isEqualToString:@"appex"];
    dispatch_sync(_queue, ^{ [self rs_reloadLocked]; });
    // Names as strings: UIKit is not linked. Each one is the constant's own value.
    for (NSString *name in @[@"UIApplicationDidEnterBackgroundNotification", @"UIApplicationWillTerminateNotification",
                             @"NSExtensionHostWillResignActiveNotification", @"NSExtensionHostDidEnterBackgroundNotification"]) {
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(rs_flushNow:) name:name object:nil];
    }
    return self;
}

#pragma mark Storage (call on _queue)

- (NSDictionary *)rs_readDiskLocked {
    NSData *data = [NSData dataWithContentsOfFile:_path options:0 error:NULL];
    if (data.length == 0) return @{};
    id plist = [NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable format:NULL error:NULL];
    return [plist isKindOfClass:NSDictionary.class] ? plist : @{};
}

- (void)rs_reloadLocked {
    // Stamp before reading: if the file changes in between, the next read just reloads once more.
    _stamp = RSStampOf(_path);
    if (_replaceAll) return; // the whole domain is being replaced: what is on disk no longer matters
    NSMutableDictionary *merged = [[self rs_readDiskLocked] mutableCopy];
    for (NSString *key in _dirtyKeys) {
        id value = _values[key];
        if (value != nil) merged[key] = value; else [merged removeObjectForKey:key];
    }
    _values = merged;
}

- (void)rs_reloadIfChangedLocked {
    if (!RSStampEqual(RSStampOf(_path), _stamp)) [self rs_reloadLocked];
}

- (BOOL)rs_flushLocked {
    if (!_replaceAll && _dirtyKeys.count == 0) return YES;
    int fd = open(_lockPath.fileSystemRepresentation, O_RDWR | O_CREAT | O_CLOEXEC, 0644);
    if (fd >= 0) flock(fd, LOCK_EX);
    NSMutableDictionary *target;
    if (_replaceAll) {
        target = [_values mutableCopy];
    } else {
        target = [[self rs_readDiskLocked] mutableCopy]; // the other process's latest, under the lock
        for (NSString *key in _dirtyKeys) {
            id value = _values[key];
            if (value != nil) target[key] = value; else [target removeObjectForKey:key];
        }
    }
    NSError *error = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:target format:NSPropertyListBinaryFormat_v1_0 options:0 error:&error];
    BOOL ok = data != nil && [data writeToFile:_path options:NSDataWritingAtomic error:&error];
    if (ok) {
        _values = target;
        _stamp = RSStampOf(_path);
        [_dirtyKeys removeAllObjects];
        _replaceAll = NO;
    } else {
        RSLog(@"clone defaults %@: write failed %@", _suite, error); // changes stay pending; retried next time
    }
    if (fd >= 0) { flock(fd, LOCK_UN); close(fd); }
    return ok;
}

- (void)rs_changedLocked {
    if (_writeThrough) { [self rs_flushLocked]; return; }
    if (_flushScheduled) return;
    _flushScheduled = YES;
    dispatch_async(_queue, ^{
        self->_flushScheduled = NO;
        [self rs_flushLocked];
    });
}

- (void)rs_flushNow:(NSNotification *)note {
    dispatch_sync(_queue, ^{ [self rs_flushLocked]; });
}

- (void)rs_postChange {
    [NSNotificationCenter.defaultCenter postNotificationName:NSUserDefaultsDidChangeNotification object:self];
}

#pragma mark Primitives

- (id)objectForKey:(NSString *)key {
    if (![key isKindOfClass:NSString.class]) return nil;
    __block id value = nil;
    dispatch_sync(_queue, ^{
        [self rs_reloadIfChangedLocked];
        value = self->_values[key] ?: self->_registered[key];
    });
    if (value == nil && [key hasPrefix:@"Apple"]) {
        value = [NSUserDefaults.standardUserDefaults persistentDomainForName:NSGlobalDomain][key];
    }
    return value;
}

- (void)setObject:(id)value forKey:(NSString *)key {
    if (![key isKindOfClass:NSString.class]) return;
    if (value == nil) { [self removeObjectForKey:key]; return; }
    id stored = RSPlistCopy(value);
    if (stored == nil) {
        RSLog(@"clone defaults %@: dropped non-plist value for %@ (%@)", _suite, key, [value class]);
        return;
    }
    dispatch_sync(_queue, ^{
        self->_values[key] = stored;
        [self->_dirtyKeys addObject:key];
        [self rs_changedLocked];
    });
    [self rs_postChange];
}

- (void)removeObjectForKey:(NSString *)key {
    if (![key isKindOfClass:NSString.class]) return;
    dispatch_sync(_queue, ^{
        [self->_values removeObjectForKey:key];
        [self->_dirtyKeys addObject:key];
        [self rs_changedLocked];
    });
    [self rs_postChange];
}

- (void)registerDefaults:(NSDictionary<NSString *, id> *)registrationDictionary {
    if (![registrationDictionary isKindOfClass:NSDictionary.class]) return;
    NSDictionary *copy = RSPlistCopy(registrationDictionary) ?: registrationDictionary;
    dispatch_sync(_queue, ^{ [self->_registered addEntriesFromDictionary:copy]; });
}

- (NSDictionary<NSString *, id> *)dictionaryRepresentation {
    __block NSMutableDictionary *all;
    dispatch_sync(_queue, ^{
        [self rs_reloadIfChangedLocked];
        all = [self->_registered mutableCopy];
        [all addEntriesFromDictionary:self->_values];
    });
    return [all copy];
}

- (BOOL)synchronize {
    __block BOOL ok;
    dispatch_sync(_queue, ^{
        ok = [self rs_flushLocked];
        [self rs_reloadIfChangedLocked];
    });
    return ok;
}

- (NSDictionary<NSString *, id> *)persistentDomainForName:(NSString *)domainName {
    if (![domainName isEqualToString:_suite]) return [super persistentDomainForName:domainName];
    __block NSDictionary *snapshot;
    dispatch_sync(_queue, ^{
        [self rs_reloadIfChangedLocked];
        snapshot = [self->_values copy];
    });
    return snapshot;
}

- (void)setPersistentDomain:(NSDictionary<NSString *, id> *)domain forName:(NSString *)domainName {
    if (![domainName isEqualToString:_suite]) { [super setPersistentDomain:domain forName:domainName]; return; }
    NSDictionary *copy = RSPlistCopy(domain ?: @{});
    if (![copy isKindOfClass:NSDictionary.class]) return;
    dispatch_sync(_queue, ^{
        self->_values = [copy mutableCopy];
        self->_replaceAll = YES;
        [self->_dirtyKeys removeAllObjects];
        [self rs_changedLocked];
    });
    [self rs_postChange];
}

- (void)removePersistentDomainForName:(NSString *)domainName {
    if (![domainName isEqualToString:_suite]) { [super removePersistentDomainForName:domainName]; return; }
    [self setPersistentDomain:@{} forName:domainName];
}

- (BOOL)objectIsForcedForKey:(NSString *)key { return NO; }
- (BOOL)objectIsForcedForKey:(NSString *)key inDomain:(NSString *)domain { return NO; }

// NSUserDefaults answers KVC with its values; keep that on this store.
- (id)valueForKey:(NSString *)key { return [self objectForKey:key]; }
- (void)setValue:(id)value forKey:(NSString *)key { [self setObject:value forKey:key]; }

#pragma mark Typed accessors, all through objectForKey: / setObject:forKey:

- (NSString *)stringForKey:(NSString *)key {
    id v = [self objectForKey:key];
    if ([v isKindOfClass:NSString.class]) return v;
    if ([v isKindOfClass:NSNumber.class]) return [v stringValue];
    return nil;
}
- (NSArray *)arrayForKey:(NSString *)key {
    id v = [self objectForKey:key];
    return [v isKindOfClass:NSArray.class] ? v : nil;
}
- (NSDictionary<NSString *, id> *)dictionaryForKey:(NSString *)key {
    id v = [self objectForKey:key];
    return [v isKindOfClass:NSDictionary.class] ? v : nil;
}
- (NSData *)dataForKey:(NSString *)key {
    id v = [self objectForKey:key];
    return [v isKindOfClass:NSData.class] ? v : nil;
}
- (NSArray<NSString *> *)stringArrayForKey:(NSString *)key {
    NSArray *v = [self arrayForKey:key];
    for (id item in v) if (![item isKindOfClass:NSString.class]) return nil;
    return v;
}
- (NSInteger)integerForKey:(NSString *)key {
    id v = [self objectForKey:key];
    return ([v isKindOfClass:NSNumber.class] || [v isKindOfClass:NSString.class]) ? [v integerValue] : 0;
}
- (float)floatForKey:(NSString *)key {
    id v = [self objectForKey:key];
    return ([v isKindOfClass:NSNumber.class] || [v isKindOfClass:NSString.class]) ? [v floatValue] : 0;
}
- (double)doubleForKey:(NSString *)key {
    id v = [self objectForKey:key];
    return ([v isKindOfClass:NSNumber.class] || [v isKindOfClass:NSString.class]) ? [v doubleValue] : 0;
}
- (BOOL)boolForKey:(NSString *)key {
    id v = [self objectForKey:key];
    return ([v isKindOfClass:NSNumber.class] || [v isKindOfClass:NSString.class]) ? [v boolValue] : NO;
}
- (NSURL *)URLForKey:(NSString *)key {
    id v = [self objectForKey:key];
    if ([v isKindOfClass:NSString.class]) return [NSURL fileURLWithPath:[v stringByExpandingTildeInPath]];
    if ([v isKindOfClass:NSData.class]) {
        id url = [NSKeyedUnarchiver unarchivedObjectOfClass:NSURL.class fromData:v error:NULL];
        return [url isKindOfClass:NSURL.class] ? url : nil;
    }
    return nil;
}
- (void)setInteger:(NSInteger)value forKey:(NSString *)key { [self setObject:@(value) forKey:key]; }
- (void)setFloat:(float)value forKey:(NSString *)key { [self setObject:@(value) forKey:key]; }
- (void)setDouble:(double)value forKey:(NSString *)key { [self setObject:@(value) forKey:key]; }
- (void)setBool:(BOOL)value forKey:(NSString *)key { [self setObject:@(value) forKey:key]; }
- (void)setURL:(NSURL *)url forKey:(NSString *)key {
    if (url == nil) { [self removeObjectForKey:key]; return; }
    NSData *data = [NSKeyedArchiver archivedDataWithRootObject:url requiringSecureCoding:NO error:NULL];
    if (data != nil) [self setObject:data forKey:key];
}

- (NSString *)description {
    return [NSString stringWithFormat:@"<RSCloneDefaults %p suite=%@ path=%@>", self, _suite, _path];
}

@end

static BOOL RSIsGroupSuite(NSString *suite) {
    return [suite isKindOfClass:NSString.class] && ([suite hasPrefix:@"group."] || [gRealGroups containsObject:suite]);
}

// One store per suite per process (like NSUserDefaults, whose instances of a suite share one cache).
static RSCloneDefaults *RSCloneDefaultsFor(NSString *suite) {
    static NSMutableDictionary<NSString *, RSCloneDefaults *> *stores;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ stores = [NSMutableDictionary dictionary]; });
    @synchronized (stores) {
        RSCloneDefaults *store = stores[suite];
        if (store != nil) return store;
        NSString *root = RSCloneRootPath(suite);
        if (root == nil) return nil;
        NSString *file = [[suite stringByReplacingOccurrencesOfString:@"/" withString:@"_"] stringByAppendingPathExtension:@"plist"];
        NSString *path = [[root stringByAppendingPathComponent:@"Library/Preferences"] stringByAppendingPathComponent:file];
        store = [[RSCloneDefaults alloc] initWithCloneSuite:suite path:path];
        if (store != nil) stores[suite] = store;
        return store;
    }
}

// An init method consumes the +alloc'ed receiver. When we answer with another object, initialise the
// receiver as a plain instance and release it, so it neither leaks nor is deallocated uninitialised.
// ARC treats this function pointer's result as +0 and retains it; the CFRelease balances init's +1.
static void RSDiscardReceiver(id receiver, SEL cmd) {
    id plain = orig_initWithSuite(receiver, cmd, nil);
    if (plain != nil) CFRelease((__bridge CFTypeRef)plain);
}

static id rs_initWithSuite(id self, SEL _cmd, NSString *suite) {
    if (gCloneID != nil && RSIsGroupSuite(suite)) {
        // Only a plain NSUserDefaults receiver may be swapped for our store. An app's own subclass
        // (`class AppDefaults: UserDefaults` calling super.init(suiteName:)) must get an instance of
        // itself back, so it gets the process-private suite below instead.
        RSCloneDefaults *store = object_getClass(self) == NSUserDefaults.class ? RSCloneDefaultsFor(suite) : nil;
        if (store != nil) {
            RSDiscardReceiver(self, _cmd);
            RSLog(@"clone defaults suite %@ -> %@", suite, store);
            // The caller of an init owns its result (+1). ARC returns this function's value at +0, so
            // hand over one extra retain; the cache keeps its own.
            return (__bridge id)CFBridgingRetain(store);
        }
        // No usable group container: a suite private to this process, never the original's.
        NSString *local = [NSString stringWithFormat:@"rustore.clone.%@.%@", gCloneID, suite];
        RSLog(@"clone defaults suite %@ -> private %@", suite, local);
        return orig_initWithSuite(self, _cmd, local);
    }
    if (suite != nil && gPrimaryGroup != nil && [suite hasPrefix:@"group."]
        && ![gRealGroups containsObject:suite]) {
        RSLog(@"defaults suite %@ -> %@", suite, gPrimaryGroup);
        return orig_initWithSuite(self, _cmd, gPrimaryGroup);
    }
    return orig_initWithSuite(self, _cmd, suite);
}

#pragma mark - Keychain access groups

// The app shares keychain items under groups the vendor's signature held (its own
// team prefix, or ours plus a name like "<TEAM>.ru.yandex.mobile.auth" that it
// builds at runtime). iOS matches access groups against the entitlement as exact
// strings, and ours is the literal "<TEAM>.*", so any such group fails with
// errSecMissingEntitlement. Drop every group we do not literally hold, so the item
// lands in our default group.
static CFDictionaryRef RSRewriteQuery(CFDictionaryRef query) {
    if (query == NULL || gKeychainGroups == nil) return NULL;
    NSDictionary *q = (__bridge NSDictionary *)query;
    id group = q[(__bridge id)kSecAttrAccessGroup];
    if (![group isKindOfClass:NSString.class]) return NULL;
    if ([gKeychainGroups containsObject:group]) return NULL;
    RSLog(@"keychain group %@ -> default", group);
    NSMutableDictionary *rewritten = [q mutableCopy];
    [rewritten removeObjectForKey:(__bridge id)kSecAttrAccessGroup];
    return (CFDictionaryRef)CFBridgingRetain(rewritten);
}

// The real functions, bound in this image (dyld never interposes the interposer itself).
// volatile keeps them as pointers in __data: without it the compiler calls through this
// image's GOT, and a vendor sideload patch that fishhooks every image (blatantsPatch.dylib
// in Raiffeisen and ~90 other catalog IPAs) points that GOT back at its own hook, which
// calls ours again until the stack overflows at launch.
static OSStatus (* volatile orig_SecItemAdd)(CFDictionaryRef, CFTypeRef *) = SecItemAdd;
static OSStatus (* volatile orig_SecItemCopyMatching)(CFDictionaryRef, CFTypeRef *) = SecItemCopyMatching;
static OSStatus (* volatile orig_SecItemUpdate)(CFDictionaryRef, CFDictionaryRef) = SecItemUpdate;
static OSStatus (* volatile orig_SecItemDelete)(CFDictionaryRef) = SecItemDelete;
// fishhook reports what it replaced here; the values are never used (they may already be interposed).
static void *gRebindUnused[4];

// Two groups the app keeps apart now share our default one, so a second add of
// the same item reports a duplicate. The app means to store it: replace the old one.
static OSStatus RSReplaceDuplicate(CFDictionaryRef rewritten, CFTypeRef *result) {
    NSDictionary *q = (__bridge NSDictionary *)rewritten;
    NSMutableDictionary *match = [NSMutableDictionary dictionary];
    for (id key in @[(__bridge id)kSecClass, (__bridge id)kSecAttrService, (__bridge id)kSecAttrAccount,
                     (__bridge id)kSecAttrServer, (__bridge id)kSecAttrSynchronizable]) {
        if (q[key] != nil) match[key] = q[key];
    }
    if (match.count < 2) return errSecDuplicateItem; // too vague to delete safely
    orig_SecItemDelete((__bridge CFDictionaryRef)match);
    return orig_SecItemAdd(rewritten, result);
}

// Debug builds trace every keychain call: which item, which group, and what iOS answered.
static void RSTrace(const char *call, CFDictionaryRef query, BOOL rewritten, OSStatus status) {
#ifdef RUSTORE_COMPAT_DEBUG
    NSDictionary *q = (__bridge NSDictionary *)query;
    RSLog(@"%s status=%d rewritten=%d class=%@ service=%@ account=%@ group=%@ accessible=%@ token=%@", call, (int)status,
          rewritten, q[(__bridge id)kSecClass], q[(__bridge id)kSecAttrService], q[(__bridge id)kSecAttrAccount],
          q[(__bridge id)kSecAttrAccessGroup], q[(__bridge id)kSecAttrAccessible], q[(__bridge id)kSecAttrTokenID]);
#else
    (void)call; (void)query; (void)rewritten; (void)status;
#endif
}

static OSStatus rs_SecItemAdd(CFDictionaryRef query, CFTypeRef *result) {
    CFDictionaryRef r = RSRewriteQuery(query);
    OSStatus status = orig_SecItemAdd(r ?: query, result);
    if (r && status == errSecDuplicateItem) status = RSReplaceDuplicate(r, result);
    RSTrace("add", query, r != NULL, status);
    if (r) CFRelease(r);
    return status;
}
// ВКонтакте never used Face ID, yet a re-signed build can hold a login/app-lock keychain item
// whose access-control still demands biometry; VK reads it directly (not via its biometry provider,
// so the SAKBiometryInfoProvider hooks cannot stop it), and every read makes iOS put up Face ID —
// the endless prompt customers report. For VK ONLY, on READS ONLY, tell the keychain to skip
// auth-requiring items instead of prompting (kSecUseAuthenticationUISkip); VK falls back to normal
// password/SMS login and no Face ID is shown. Two hard limits learned the hard way:
//   1. READS ONLY — never add/update/delete. UISkip on the write path broke VK photo upload.
//   2. NEVER touch the session token (com.vk.passepartout.authorizedUserSession*). It is NOT
//      biometric and VK/photo upload read it constantly; skipping or altering it breaks uploads.
// Every other app is untouched (banking apps keep real biometry). Returns a retained copy, or NULL.
static CFDictionaryRef RSVKSkipAuthUIForRead(CFDictionaryRef base) {
    if (!gIsVK || base == NULL) return NULL;
    NSDictionary *q = (__bridge NSDictionary *)base;
    if (q[(__bridge id)kSecUseAuthenticationUI] != nil) return NULL; // caller was explicit; respect it
    id svc = q[(__bridge id)kSecAttrService];
    if ([svc isKindOfClass:NSString.class] && [svc hasPrefix:@"com.vk.passepartout"]) return NULL; // token: leave alone
    NSMutableDictionary *m = [q mutableCopy];
    m[(__bridge id)kSecUseAuthenticationUI] = (__bridge id)kSecUseAuthenticationUISkip;
    return (CFDictionaryRef)CFBridgingRetain(m);
}

static OSStatus rs_SecItemCopyMatching(CFDictionaryRef query, CFTypeRef *result) {
    CFDictionaryRef r = RSRewriteQuery(query);
    CFDictionaryRef skip = RSVKSkipAuthUIForRead(r ?: query);
    OSStatus status = orig_SecItemCopyMatching(skip ?: r ?: query, result);
    RSTrace("copy", query, r != NULL, status);
    if (skip) CFRelease(skip);
    if (r) CFRelease(r);
    return status;
}
static OSStatus rs_SecItemUpdate(CFDictionaryRef query, CFDictionaryRef attributes) {
    CFDictionaryRef r = RSRewriteQuery(query);
    OSStatus status = orig_SecItemUpdate(r ?: query, attributes);
    RSTrace("update", query, r != NULL, status);
    if (r) CFRelease(r);
    return status;
}
static OSStatus rs_SecItemDelete(CFDictionaryRef query) {
    CFDictionaryRef r = RSRewriteQuery(query);
    OSStatus status = orig_SecItemDelete(r ?: query);
    RSTrace("delete", query, r != NULL, status);
    if (r) CFRelease(r);
    return status;
}

// Images linked with chained fixups keep their import table in read-only memory on newer
// iOS, which fishhook cannot patch. dyld interposing covers every image in the process.
#define RS_INTERPOSE(replacement, replacee) \
    __attribute__((used)) static const struct { const void *new_fn; const void *old_fn; } _rs_interpose_##replacee \
    __attribute__((section("__DATA,__interpose"))) = { (const void *)(unsigned long)&replacement, (const void *)(unsigned long)&replacee }
RS_INTERPOSE(rs_SecItemAdd, SecItemAdd);
RS_INTERPOSE(rs_SecItemCopyMatching, SecItemCopyMatching);
RS_INTERPOSE(rs_SecItemUpdate, SecItemUpdate);
RS_INTERPOSE(rs_SecItemDelete, SecItemDelete);

#pragma mark - Hide injected images from the app's own anti-tamper

// RASP-hardened apps (VK's Orwell/Analytics) enumerate loaded images with _dyld_image_count /
// _dyld_get_image_name and flag the session as tampered when they spot a dylib we injected
// (RuStoreCompat / VKRelay / libsubstrate). A flagged VK session still *reads* (music, text,
// notifications) but its server blocks *high-risk* actions: sending voice messages, photos and
// video fail with a red "!". OrwellVK — the mod whose uploads work — hooks _dyld_get_image_name
// to make its injected images report an innocuous name.
//
// IMPORTANT: we do NOT touch _dyld_image_count or the per-index header/slide. Collapsing the
// image count (an earlier attempt) crashed VK at launch: the ObjC/Swift runtime and dyld cache
// the real count and then index by it, so a shortened count / shifted indices / a NULL header
// faults. Keeping the count and every index exactly as dyld reports them, and only rewriting the
// *name string* for our own images, leaves every consumer consistent while still defeating a
// name-based scan. Gated behind gHideImages (VK only); a pure pass-through for every other app.
static BOOL gHideImages = NO;
// The real function, captured at static init (dyld never interposes the interposer's own image, so
// this binds to libdyld's _dyld_get_image_name — NOT our rs_dyld_name). Do NOT resolve it with
// dlsym(RTLD_NEXT) at call time: RTLD_NEXT searches images loaded AFTER ours, but libdyld loads
// BEFORE us, so dlsym returns NULL (or, worse, our own interposed symbol) and the first call to
// _dyld_get_image_name faults / recurses — crashing every shimmed app at launch. volatile, like
// orig_SecItemAdd above, keeps it a __data pointer out of a fishhookable GOT slot.
static const char *(* volatile o_dyld_name)(uint32_t) = _dyld_get_image_name;
// A real, innocuous image path handed back in place of ours. libMobileGestalt is always present.
static const char *const kRSDecoyImageName = "/usr/lib/libMobileGestalt.dylib";

static BOOL RSImageHidden(const char *name) {
    if (name == NULL) return NO;
    const char *b = strrchr(name, '/'); b = b ? b + 1 : name;
    return strstr(b, "RuStoreCompat") || strstr(b, "VKRelay")
        || strstr(b, "substrate")     || strstr(b, "Substrate")
        || strstr(b, "libhooker")     || strstr(b, "TweakInject")
        || strstr(name, "/MobileSubstrate");
}

static const char *rs_dyld_name(uint32_t i) {
    const char *name = o_dyld_name(i);
    if (gHideImages && RSImageHidden(name)) return kRSDecoyImageName;
    return name;
}
RS_INTERPOSE(rs_dyld_name, _dyld_get_image_name);

#pragma mark - Original bundle ID

static NSString *(*orig_bundleIdentifier)(id, SEL);
static NSDictionary *(*orig_infoDictionary)(id, SEL);
static id (*orig_objectForInfoKey)(id, SEL, NSString *);

static NSString *rs_bundleIdentifier(id self, SEL _cmd) {
    // For VK, the notification / push system (UNUserNotificationCenter → usernotificationsd) reads
    // the main-bundle id through THIS getter and refuses notifications when it is not the installed
    // app's real id: requestAuthorization returns UNErrorCodeNotificationsNotAllowed(1) and the
    // device drops every alert AND VoIP push (device-confirmed). So return the REAL id from the
    // getter for VK; its music/audio catalog reads the vendor id through CFBundleIdentifier
    // (infoDictionary / objectForInfoDictionaryKey), which stay spoofed below — so music keeps
    // working while notifications and calls start working.
    if (self == gMainBundle && !gIsVK) return gOriginalBundleID;
    return orig_bundleIdentifier(self, _cmd);
}

// CFBundleIdentifier (the Info.plist dict) is ALWAYS the vendor id for VK's music/audio catalog.
// Keeping it consistent matters: a caller-based scheme (real for some readers, vendor for others)
// made the push system register under two identities, so iOS issued a fresh APNs token almost every
// launch and the relay's stored token went stale → notifications arrived only on alternate launches
// (device-confirmed). Notification authorization is handled out-of-band by VKRelay via a
// real-bundle-scoped UNUserNotificationCenter (the initWithBundleIdentifier: SPI), so the dict can
// stay vendor without blocking notifications. The getter (-bundleIdentifier) stays REAL for VK (see
// rs_bundleIdentifier) because the VoIP push registration keys its topic off it.
static NSDictionary *rs_infoDictionary(id self, SEL _cmd) {
    NSDictionary *info = orig_infoDictionary(self, _cmd);
    if (self != gMainBundle || info == nil) return info;
    @synchronized (gMainBundle) {
        if (gSpoofedInfo == nil) {
            NSMutableDictionary *copy = [info mutableCopy];
            copy[@"CFBundleIdentifier"] = gOriginalBundleID;
            gSpoofedInfo = [copy copy];
        }
        return gSpoofedInfo;
    }
}

static id rs_objectForInfoKey(id self, SEL _cmd, NSString *key) {
    if (self == gMainBundle && [key isEqualToString:@"CFBundleIdentifier"]) return gOriginalBundleID;
    return orig_objectForInfoKey(self, _cmd, key);
}


// Once the app sees its original ID, it may look its own bundle up by it
// (`Bundle(identifier: Bundle.main.bundleIdentifier!)!`); iOS registered the bundle
// under our ID and would return nil.
static NSBundle *(*orig_bundleWithIdentifier)(id, SEL, NSString *);

static NSBundle *rs_bundleWithIdentifier(id self, SEL _cmd, NSString *identifier) {
    if ([identifier isEqualToString:gOriginalBundleID]) return gMainBundle;
    return orig_bundleWithIdentifier(self, _cmd, identifier);
}

#pragma mark - CloudKit without an iCloud entitlement

// Apps with their own iCloud sync (VK Video) create a CKContainer while launching.
// A re-signed copy holds no iCloud container, and CloudKit then traps the process.
// Such calls get an inert container that reports "no iCloud account" instead.
static Class gInertContainerClass;
static void RSSwizzle(Class cls, SEL selector, IMP replacement, void *store);

static id rs_inertContainer(void) {
    return class_createInstance(gInertContainerClass, 0);
}

static id rs_defaultContainer(id self, SEL _cmd) { return rs_inertContainer(); }
static id rs_containerWithIdentifier(id self, SEL _cmd, NSString *identifier) { return rs_inertContainer(); }
static id rs_inertNil(id self, SEL _cmd) { return nil; }
static NSString *rs_inertIdentifier(id self, SEL _cmd) { return @""; }

static void rs_inertAccountStatus(id self, SEL _cmd, void (^handler)(NSInteger, NSError *)) {
    if (handler == nil) return;
    dispatch_async(dispatch_get_main_queue(), ^{ handler(3 /* CKAccountStatusNoAccount */, nil); });
}

static void rs_inertFetchUser(id self, SEL _cmd, void (^handler)(id, NSError *)) {
    if (handler == nil) return;
    NSError *error = [NSError errorWithDomain:@"CKErrorDomain" code:9 /* CKErrorNotAuthenticated */ userInfo:nil];
    dispatch_async(dispatch_get_main_queue(), ^{ handler(nil, error); });
}

static void RSInstallInertCloudKit(void) {
    Class container = NSClassFromString(@"CKContainer");
    if (container == Nil) return;
    gInertContainerClass = objc_allocateClassPair(container, "RSInertContainer", 0);
    if (gInertContainerClass == Nil) return;
    class_addMethod(gInertContainerClass, @selector(privateCloudDatabase), (IMP)rs_inertNil, "@@:");
    class_addMethod(gInertContainerClass, @selector(publicCloudDatabase), (IMP)rs_inertNil, "@@:");
    class_addMethod(gInertContainerClass, @selector(sharedCloudDatabase), (IMP)rs_inertNil, "@@:");
    class_addMethod(gInertContainerClass, @selector(containerIdentifier), (IMP)rs_inertIdentifier, "@@:");
    class_addMethod(gInertContainerClass, @selector(accountStatusWithCompletionHandler:), (IMP)rs_inertAccountStatus, "v@:@?");
    class_addMethod(gInertContainerClass, @selector(fetchUserRecordIDWithCompletionHandler:), (IMP)rs_inertFetchUser, "v@:@?");
    objc_registerClassPair(gInertContainerClass);
    static IMP unusedA, unusedB;
    RSSwizzle(object_getClass(container), @selector(defaultContainer), (IMP)rs_defaultContainer, &unusedA);
    RSSwizzle(object_getClass(container), @selector(containerWithIdentifier:), (IMP)rs_containerWithIdentifier, &unusedB);
}

#pragma mark - Siri without a Siri entitlement

// Apps with Siri intents (VK) ask +[INPreferences siriAuthorizationStatus] while launching.
// A copy signed under a wildcard App ID holds no com.apple.developer.siri, and Intents then
// throws "process missing entitlement", which terminates the app. Such calls get "denied".
static NSInteger rs_siriDenied(id self, SEL _cmd) { return 2; /* INSiriAuthorizationStatusDenied */ }

static void rs_requestSiriDenied(id self, SEL _cmd, void (^handler)(NSInteger)) {
    if (handler == nil) return;
    dispatch_async(dispatch_get_main_queue(), ^{ handler(2); });
}

static void RSInstallDeniedSiri(void) {
    Class preferences = NSClassFromString(@"INPreferences");
    if (preferences == Nil) return;
    static IMP unusedA, unusedB;
    RSSwizzle(object_getClass(preferences), @selector(siriAuthorizationStatus), (IMP)rs_siriDenied, &unusedA);
    RSSwizzle(object_getClass(preferences), sel_registerName("requestSiriAuthorization:"), (IMP)rs_requestSiriDenied, &unusedB);
}

#pragma mark - Roblox forced-upgrade prompt

// Roblox asks its servers whether this client version is still allowed and, when it
// is not, shows a blocking "please upgrade" dialog from handleForceUpgrade:weakSelf:.
// A copy that cannot be updated through the App Store only needs the dialog gone.
static void rs_ignoreForceUpgrade(id self, SEL _cmd, id first, id second) {}
static BOOL rs_refuseForceUpdate(id self, SEL _cmd) { return NO; }

static void RSSuppressForceUpgrade(void) {
    const char *image = _dyld_get_image_name(0);
    if (image == NULL) return;
    unsigned int count = 0;
    const char **names = objc_copyClassNamesForImage(image, &count);
    SEL handle = sel_registerName("handleForceUpgrade:weakSelf:");
    SEL allow = sel_registerName("shouldAllowForceUpdate");
    for (unsigned int i = 0; i < count; i++) {
        Class cls = objc_getClass(names[i]);
        if (cls == Nil) continue;
        Method method = class_getInstanceMethod(cls, handle);
        if (method != NULL && class_getSuperclass(cls) != Nil
            && class_getInstanceMethod(class_getSuperclass(cls), handle) != method) {
            method_setImplementation(method, (IMP)rs_ignoreForceUpgrade);
            RSLog(@"force upgrade dialog disabled in %s", names[i]);
        }
        method = class_getInstanceMethod(cls, allow);
        if (method != NULL && class_getSuperclass(cls) != Nil
            && class_getInstanceMethod(class_getSuperclass(cls), allow) != method) {
            method_setImplementation(method, (IMP)rs_refuseForceUpdate);
        }
    }
    free(names);
}

#pragma mark - Anti-tamper diagnostics (debug builds only)

#ifdef RUSTORE_COMPAT_DEBUG
#include <execinfo.h>
#include <signal.h>
#include <pthread.h>
#include <fcntl.h>
#include <unistd.h>

// Force any jailbreak-detection method to report "not jailbroken". These selectors come from
// ChefPathBase (T-Invest): a re-signed copy must still answer NO so the app does not self-kill.
static BOOL rs_jbFalse(id self, SEL _cmd) { return NO; }
static BOOL rs_jbFalseArg(id self, SEL _cmd, BOOL skip) { (void)skip; return NO; }

static void (*orig_exit)(int);
static void rs_logBacktrace(const char *why) {
    void *frames[64];
    int n = backtrace(frames, 64);
    char **syms = backtrace_symbols(frames, n);
    RSLog(@"=== %s backtrace (%d) ===", why, n);
    for (int i = 0; i < n && syms; i++) RSLog(@"  %s", syms[i]);
    if (syms) free(syms);
}

static void RSBypassJailbreak(void) {
    static const char *zeroArg[] = {"isJailbroken", "isDeviceJailbroken", "isJailbreak", "jailbroken",
                                    "checkJBBySandboxIntegrity", "isJailBroken", "jailbreakStatus", NULL};
    static const char *oneArg[] = {"isJailbrokenWithSkipAdvancedJailbreakValidation:", NULL};
    unsigned int classCount = 0;
    Class *classes = objc_copyClassList(&classCount);
    for (unsigned int c = 0; c < classCount; c++) {
        Class cls = classes[c];
        const char *cn = class_getName(cls);
        if (cn == NULL) continue;
        for (int i = 0; zeroArg[i]; i++) {
            SEL sel = sel_registerName(zeroArg[i]);
            Method m = class_getInstanceMethod(cls, sel);
            if (m != NULL && class_getInstanceMethod(class_getSuperclass(cls), sel) != m) {
                const char *enc = method_getTypeEncoding(m);
                if (enc && (enc[0] == 'B' || enc[0] == 'c' || enc[0] == 'i')) {
                    method_setImplementation(m, (IMP)rs_jbFalse);
                    RSLog(@"jb-bypass %s -%s -> NO", cn, zeroArg[i]);
                }
            }
        }
        for (int i = 0; oneArg[i]; i++) {
            SEL sel = sel_registerName(oneArg[i]);
            Method m = class_getInstanceMethod(cls, sel);
            if (m != NULL && class_getInstanceMethod(class_getSuperclass(cls), sel) != m) {
                method_setImplementation(m, (IMP)rs_jbFalseArg);
                RSLog(@"jb-bypass %s -%s -> NO", cn, oneArg[i]);
            }
        }
    }
    if (classes) free(classes);
}

static void rs_atexitLog(void) { rs_logBacktrace("atexit"); }

// Main-thread sampler: after a delay, signal the main thread to dump its own stack, so a hang on
// the launch screen shows where it is stuck.
static pthread_t gMainThread;
static int gLogFd = -1;

static void rs_sigusr1(int sig) {
    (void)sig;
    const char *hdr = "=== SIGUSR1 main-thread sample ===\n";
    if (gLogFd >= 0) write(gLogFd, hdr, strlen(hdr));
    void *frames[64];
    int n = backtrace(frames, 64);
    if (gLogFd >= 0) backtrace_symbols_fd(frames, n, gLogFd);
}


// Debug: log the anti-tamper's environment probes (NO behavior change yet) with thread id, so we can
// see exactly which C primitive it uses to conclude "tampered", then neutralize only that one.
#include <sys/sysctl.h>
#include <sys/stat.h>
#include <sys/mount.h>
extern int ptrace(int, pid_t, caddr_t, int);
static void rs_probe(const char *fmt, ...) {
    if (gLogFd < 0) return;
    char buf[400]; uint64_t tid = 0; pthread_threadid_np(NULL, &tid);
    int pre = snprintf(buf, sizeof buf, "PROBE t=%llu ", (unsigned long long)tid);
    va_list ap; va_start(ap, fmt); vsnprintf(buf+pre, sizeof buf-pre, fmt, ap); va_end(ap);
    size_t n = strlen(buf); if (n < sizeof buf - 1) { buf[n]='\n'; buf[n+1]=0; }
    write(gLogFd, buf, strlen(buf));
}
static int (*o_sysctl)(int *, u_int, void *, size_t *, void *, size_t);
static int rs_sysctl(int *name, u_int nlen, void *op, size_t *os, void *np, size_t nl) {
    if (!o_sysctl) o_sysctl = (void*)dlsym(RTLD_NEXT, "sysctl");
    int r = o_sysctl(name, nlen, op, os, np, nl);
    if (nlen >= 4 && name[0]==CTL_KERN && name[1]==KERN_PROC) rs_probe("sysctl KERN_PROC pid=%d -> r=%d", name[3], r);
    return r;
}
static int (*o_sysctlbyname)(const char *, void *, size_t *, void *, size_t);
static int rs_sysctlbyname(const char *nm, void *op, size_t *os, void *np, size_t nl) {
    if (!o_sysctlbyname) o_sysctlbyname = (void*)dlsym(RTLD_NEXT, "sysctlbyname");
    rs_probe("sysctlbyname %s", nm ?: "?"); return o_sysctlbyname(nm, op, os, np, nl);
}
static char *(*o_getenv)(const char *);
static char *rs_getenv(const char *k) { if (!o_getenv) o_getenv=(void*)dlsym(RTLD_NEXT,"getenv"); char *v = o_getenv(k); if (k && (strstr(k,"DYLD")||strstr(k,"INSERT")||strstr(k,"_MSSafeMode"))) rs_probe("getenv %s -> %s", k, v?v:"(null)"); return v; }
static int (*o_access)(const char *, int);
static int rs_access(const char *pth, int m) { if (!o_access) o_access=(void*)dlsym(RTLD_NEXT,"access"); int r=o_access(pth,m); if (pth && (strstr(pth,"Cydia")||strstr(pth,"jail")||strstr(pth,"/bin/")||strstr(pth,"substrate")||strstr(pth,"ssh")||strstr(pth,"apt")||strstr(pth,"/private/var/stash")||strstr(pth,"Sileo")||strstr(pth,"Zebra"))) rs_probe("access %s -> %d", pth, r); return r; }
static int (*o_stat)(const char *, void *);
static int rs_stat(const char *pth, void *st) { if (!o_stat) o_stat=(void*)dlsym(RTLD_NEXT,"stat"); int r=o_stat(pth,st); if (pth && (strstr(pth,"Cydia")||strstr(pth,"jail")||strstr(pth,"/bin/")||strstr(pth,"substrate")||strstr(pth,"Sileo")||strstr(pth,"apt"))) rs_probe("stat %s -> %d", pth, r); return r; }
static int (*o_statfs)(const char *, void *);
static int rs_statfs(const char *pth, void *b) { if (!o_statfs) o_statfs=(void*)dlsym(RTLD_NEXT,"statfs"); int r=o_statfs(pth,b); if (pth && (strcmp(pth,"/")==0 || strstr(pth,"/private"))) rs_probe("statfs %s -> %d", pth, r); return r; }
static pid_t (*o_fork)(void);
static pid_t rs_fork(void) { if (!o_fork) o_fork=(void*)dlsym(RTLD_NEXT,"fork"); rs_probe("fork() called"); return o_fork(); }
static long (*o_ptrace)(int, pid_t, void *, int);
static long rs_ptrace(int req, pid_t pid, void *a, int d) { if (!o_ptrace) o_ptrace=(void*)dlsym(RTLD_NEXT,"ptrace"); rs_probe("ptrace req=%d", req); return o_ptrace(req,pid,a,d); }
RS_INTERPOSE(rs_sysctl, sysctl);
RS_INTERPOSE(rs_sysctlbyname, sysctlbyname);
RS_INTERPOSE(rs_getenv, getenv);
RS_INTERPOSE(rs_access, access);
RS_INTERPOSE(rs_stat, stat);
RS_INTERPOSE(rs_statfs, statfs);
RS_INTERPOSE(rs_fork, fork);
RS_INTERPOSE(rs_ptrace, ptrace);

// Debug: catch any process-termination call, log the caller, and PARK the calling thread instead
// of dying. If the app then keeps running, the kill was a background anti-tamper exit we can scope.
static void rs_logFd(const char *why) {
    if (gLogFd >= 0) { write(gLogFd, why, strlen(why)); write(gLogFd, "\n", 1); }
    void *frames[64]; int n = backtrace(frames, 64);
    if (gLogFd >= 0) backtrace_symbols_fd(frames, n, gLogFd);
}
static void rs_park(const char *why) { rs_logFd(why); for (;;) pause(); }
static void rs_exit(int code) { (void)code; rs_park("=== exit() parked ==="); }
static void rs_uexit(int code) { (void)code; rs_park("=== _exit() parked ==="); }
static void rs_Exit(int code) { (void)code; rs_park("=== _Exit() parked ==="); }
static void rs_abort(void) { rs_park("=== abort() parked ==="); }
RS_INTERPOSE(rs_exit, exit);
RS_INTERPOSE(rs_uexit, _exit);
RS_INTERPOSE(rs_Exit, _Exit);
RS_INTERPOSE(rs_abort, abort);

#include <mach/mach.h>
#include <dlfcn.h>

static void rs_fdprint(const char *s) { if (gLogFd >= 0) write(gLogFd, s, strlen(s)); }

// Walk a frame-pointer chain from (pc, fp) and log each return address with its symbol.
static void rs_unwind(uint64_t pc, uint64_t fp) {
    char line[512];
    for (int depth = 0; depth < 40; depth++) {
        Dl_info info; const char *sym = "?"; const char *img = "?";
        if (pc && dladdr((void *)(uintptr_t)pc, &info)) {
            sym = info.dli_sname ? info.dli_sname : "?";
            img = info.dli_fname ? strrchr(info.dli_fname, '/') + 1 : "?";
        }
        snprintf(line, sizeof line, "    0x%016llx %s %s\n", (unsigned long long)pc, img, sym);
        rs_fdprint(line);
        if (!fp) break;
        uint64_t next[2] = {0, 0}; // [0]=saved fp, [1]=saved lr
        vm_size_t got = 0;
        if (vm_read_overwrite(mach_task_self(), (vm_address_t)fp, sizeof next, (vm_address_t)next, &got) != KERN_SUCCESS || got != sizeof next) break;
        if (next[1] == 0 || next[0] <= fp) break;
        pc = next[1]; fp = next[0];
    }
}

static void *rs_samplerThread(void *arg) {
    (void)arg;
    struct timespec ts = {.tv_sec = 14, .tv_nsec = 0};
    nanosleep(&ts, NULL);
    rs_fdprint("=== ALL-THREAD SAMPLE ===\n");
    thread_act_array_t threads; mach_msg_type_number_t count = 0;
    if (task_threads(mach_task_self(), &threads, &count) != KERN_SUCCESS) return NULL;
    thread_t me = mach_thread_self();
    for (mach_msg_type_number_t i = 0; i < count; i++) {
        if (threads[i] == me) continue;
        if (thread_suspend(threads[i]) != KERN_SUCCESS) continue;
        arm_thread_state64_t st; mach_msg_type_number_t sc = ARM_THREAD_STATE64_COUNT;
        if (thread_get_state(threads[i], ARM_THREAD_STATE64, (thread_state_t)&st, &sc) == KERN_SUCCESS) {
            char hdr[64]; snprintf(hdr, sizeof hdr, "-- thread %u --\n", (unsigned)i); rs_fdprint(hdr);
            rs_unwind((uint64_t)arm_thread_state64_get_pc(st), (uint64_t)arm_thread_state64_get_fp(st));
        }
        thread_resume(threads[i]);
    }
    mach_port_deallocate(mach_task_self(), me);
    for (mach_msg_type_number_t i = 0; i < count; i++) mach_port_deallocate(mach_task_self(), threads[i]);
    rs_fdprint("=== END ALL-THREAD SAMPLE ===\n");
    return NULL;
}

static void RSInstallAntiTamperDiag(void) {
    o_sysctl=(void*)dlsym(RTLD_DEFAULT,"sysctl"); o_sysctlbyname=(void*)dlsym(RTLD_DEFAULT,"sysctlbyname");
    o_getenv=(void*)dlsym(RTLD_DEFAULT,"getenv"); o_access=(void*)dlsym(RTLD_DEFAULT,"access");
    o_stat=(void*)dlsym(RTLD_DEFAULT,"stat"); o_statfs=(void*)dlsym(RTLD_DEFAULT,"statfs");
    o_fork=(void*)dlsym(RTLD_DEFAULT,"fork"); o_ptrace=(void*)dlsym(RTLD_DEFAULT,"ptrace");
    RSBypassJailbreak();
    orig_exit = (void (*)(int))dlsym(RTLD_DEFAULT, "exit");
    atexit(rs_atexitLog);
    // The dylib constructor runs on the main thread during dyld load.
    gMainThread = pthread_self();
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/RuStoreCompat.log"];
    gLogFd = open(path.fileSystemRepresentation, O_WRONLY | O_APPEND | O_CREAT, 0644);
    struct sigaction sa; memset(&sa, 0, sizeof(sa));
    sa.sa_handler = rs_sigusr1; sa.sa_flags = SA_RESTART; sigemptyset(&sa.sa_mask);
    sigaction(SIGUSR1, &sa, NULL);
    pthread_t t; pthread_create(&t, NULL, rs_samplerThread, NULL); pthread_detach(t);
}
#endif

#pragma mark - VPN tunnel provider bundle ID

// A VPN app names its tunnel extension in the NETunnelProviderProtocol it saves. Many build that
// ID from their original bundle ID (or a sideload patch hands them the original one), so on a
// re-signed copy iOS looks for "<vendor>.PacketTunnelProvider", finds no such extension ("Found 0
// registrations") and the VPN never starts. Point any ID that is not one of our own embedded
// tunnel extensions at the one we do ship: same last name component, else the only one there is.
static NSDictionary<NSString *, NSString *> *gTunnelExtensions; // bundle ID -> extension point
static void (*orig_setProviderBundleIdentifier)(id, SEL, NSString *);

static NSString *RSTunnelProviderFor(NSString *requested) {
    if (![requested isKindOfClass:NSString.class] || gTunnelExtensions[requested] != nil) return requested;
    NSString *name = requested.pathExtension; // after the last dot: "PacketTunnelProvider"
    for (NSString *ident in gTunnelExtensions) {
        if (name.length > 0 && [ident.pathExtension isEqualToString:name]) return ident;
    }
    return gTunnelExtensions.count == 1 ? gTunnelExtensions.allKeys.firstObject : requested;
}

static void rs_setProviderBundleIdentifier(id self, SEL _cmd, NSString *requested) {
    NSString *mapped = RSTunnelProviderFor(requested);
    if (mapped != requested) RSLog(@"tunnel provider %@ -> %@", requested, mapped);
    orig_setProviderBundleIdentifier(self, _cmd, mapped);
}

// NetworkExtension may load after us: try on every image until the class exists.
static void RSTunnelAddImage(const struct mach_header *header, intptr_t slide) {
    if (orig_setProviderBundleIdentifier != NULL) return;
    Class cls = objc_getClass("NETunnelProviderProtocol");
    if (cls != Nil) {
        RSSwizzle(cls, @selector(setProviderBundleIdentifier:), (IMP)rs_setProviderBundleIdentifier, &orig_setProviderBundleIdentifier);
    }
}

static void RSInstallTunnelProviderRemap(void) {
    NSMutableDictionary *found = [NSMutableDictionary dictionary];
    NSString *plugins = NSBundle.mainBundle.builtInPlugInsPath;
    for (NSString *entry in [NSFileManager.defaultManager contentsOfDirectoryAtPath:plugins error:NULL]) {
        if (![entry.pathExtension isEqualToString:@"appex"]) continue;
        // Straight from disk: a sideload patch may rewrite what NSBundle reports.
        NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:
                              [[plugins stringByAppendingPathComponent:entry] stringByAppendingPathComponent:@"Info.plist"]];
        id ident = info[@"CFBundleIdentifier"];
        id point = [info[@"NSExtension"] isKindOfClass:NSDictionary.class] ? info[@"NSExtension"][@"NSExtensionPointIdentifier"] : nil;
        if ([ident isKindOfClass:NSString.class] && ([point isEqual:@"com.apple.networkextension.packet-tunnel"]
                                                    || [point isEqual:@"com.apple.networkextension.app-proxy"])) {
            found[ident] = point;
        }
    }
    if (found.count == 0) return;
    gTunnelExtensions = [found copy];
    RSLog(@"tunnel extensions %@", gTunnelExtensions.allKeys);
    _dyld_register_func_for_add_image(RSTunnelAddImage);
}

#pragma mark - Keychain hooks

static const char *gAppRoot;

static struct rebinding gRebindings[4];

// Called by dyld for every image, loaded now or later. Only images inside the app bundle are hooked.
static void RSAddImage(const struct mach_header *header, intptr_t slide) {
    Dl_info info;
    if (gAppRoot == NULL || dladdr(header, &info) == 0 || info.dli_fname == NULL) return;
    if (strncmp(info.dli_fname, gAppRoot, strlen(gAppRoot)) != 0) return;
    rebind_symbols_image((void *)header, slide, gRebindings, 4);
}

#pragma mark - Install

static void RSSwizzle(Class cls, SEL selector, IMP replacement, void *store) {
    Method method = class_getInstanceMethod(cls, selector);
    if (method == NULL) return;
    *(IMP *)store = method_getImplementation(method);
    method_setImplementation(method, replacement);
}

__attribute__((constructor))
static void RuStoreCompatInit(void) {
    @autoreleasepool {
        gRealGroups = RSEntitlement(@"com.apple.security.application-groups");
        if (![gRealGroups isKindOfClass:NSArray.class]) gRealGroups = @[];
        gPrimaryGroup = gRealGroups.firstObject;

        NSString *appID = RSEntitlement(@"application-identifier");
        if ([appID isKindOfClass:NSString.class]) {
            NSRange dot = [appID rangeOfString:@"."];
            if (dot.location != NSNotFound) gTeamPrefix = [appID substringToIndex:dot.location + 1];
        }
        NSMutableSet *keychainGroups = [NSMutableSet set];
        id declared = RSEntitlement(@"keychain-access-groups");
        if ([declared isKindOfClass:NSArray.class]) [keychainGroups addObjectsFromArray:declared];
        if ([appID isKindOfClass:NSString.class]) [keychainGroups addObject:appID];
        [keychainGroups addObjectsFromArray:gRealGroups];
        gKeychainGroups = [keychainGroups copy];
        gMainBundle = NSBundle.mainBundle;
        id original = [gMainBundle objectForInfoDictionaryKey:@"RuStoreOriginalBundleIdentifier"];
        if ([original isKindOfClass:NSString.class] && [(NSString *)original length] > 0
            && ![original isEqualToString:gMainBundle.bundleIdentifier]) {
            gOriginalBundleID = [original copy];
        }
        // VK client? Executable is "VKClient" whatever bundle we re-signed under; also honour a
        // recorded vendor bundle com.vk.vkclient*. Used only to skip keychain biometry on reads.
        NSString *exe = [gMainBundle objectForInfoDictionaryKey:@"CFBundleExecutable"];
        gIsVK = ([exe isKindOfClass:NSString.class] && [exe isEqualToString:@"VKClient"])
            || (gOriginalBundleID != nil && [gOriginalBundleID hasPrefix:@"com.vk.vkclient"]);
        // A clone: the runner writes RuStoreKeychainGroup = "<TEAM>.<clone app bundle ID>" into the clone
        // app and each of its extensions (only clones have it). Read before the bundle hooks below.
        // The clone id is the part after "<TEAM>.", the same in the app and in every extension.
        id cloneGroup = [gMainBundle objectForInfoDictionaryKey:@"RuStoreKeychainGroup"];
        if ([cloneGroup isKindOfClass:NSString.class] && [(NSString *)cloneGroup length] > 0) {
            NSRange dot = [cloneGroup rangeOfString:@"."];
            NSString *cloneID = dot.location == NSNotFound ? cloneGroup : [cloneGroup substringFromIndex:dot.location + 1];
            cloneID = [cloneID stringByReplacingOccurrencesOfString:@"/" withString:@"_"];
            if (cloneID.length > 0 && ![cloneID hasPrefix:@"."]) gCloneID = [cloneID copy];
        }
        RSLog(@"groups=%@ primary=%@ team=%@ original=%@ isVK=%d clone=%@", gRealGroups, gPrimaryGroup, gTeamPrefix, gOriginalBundleID, gIsVK, gCloneID);
        // VK's anti-tamper scans the loaded-image list and, finding our injected dylibs, blocks
        // high-risk actions server-side (sending voice/photo/video fail with a red "!") while still
        // allowing reads. Hide our images from its _dyld_* enumeration — VK only, like the mod.
        if (gIsVK) { gHideImages = YES; }
        // Before the bundle hooks below, so the report names our real bundle ID.
        RSTelemetryStart(gOriginalBundleID);
#ifdef RUSTORE_COMPAT_DEBUG
        RSInstallAntiTamperDiag();
#endif

        if (gOriginalBundleID != nil) {
            RSSwizzle(NSBundle.class, @selector(bundleIdentifier), (IMP)rs_bundleIdentifier, &orig_bundleIdentifier);
            RSSwizzle(NSBundle.class, @selector(infoDictionary), (IMP)rs_infoDictionary, &orig_infoDictionary);
            RSSwizzle(NSBundle.class, @selector(objectForInfoDictionaryKey:), (IMP)rs_objectForInfoKey, &orig_objectForInfoKey);
            RSSwizzle(object_getClass(NSBundle.class), @selector(bundleWithIdentifier:), (IMP)rs_bundleWithIdentifier, &orig_bundleWithIdentifier);
        }

        if ([gOriginalBundleID isEqualToString:@"com.roblox.robloxmobile"]) {
            RSSuppressForceUpgrade();
        }

        id icloudServices = RSEntitlement(@"com.apple.developer.icloud-services");
        id icloudContainers = RSEntitlement(@"com.apple.developer.icloud-container-identifiers");
        if (icloudServices == nil || ![icloudContainers isKindOfClass:NSArray.class] || [icloudContainers count] == 0) {
            RSInstallInertCloudKit();
        }

        if (RSEntitlement(@"com.apple.developer.siri") == nil) {
            RSInstallDeniedSiri();
        }

        RSInstallTunnelProviderRemap();

        // Also without any group of our own: then missing groups get a private folder.
        RSSwizzle(NSFileManager.class, @selector(containerURLForSecurityApplicationGroupIdentifier:),
                  (IMP)rs_containerURL, &orig_containerURL);
        if (gPrimaryGroup != nil) {
            // Without one, a suite named after a group already stays in the app's own preferences.
            RSSwizzle(NSUserDefaults.class, @selector(initWithSuiteName:),
                      (IMP)rs_initWithSuite, &orig_initWithSuite);
        }

        if (gTeamPrefix != nil) {
            {
                // Only the app's own code asks for foreign keychain groups. Hooking every image
                // (Apple's included) is needless and faults on libraries that cannot be written.
                NSString *bundlePath = NSBundle.mainBundle.bundlePath;
                NSRange app = [bundlePath rangeOfString:@".app"];
                NSString *root = app.location == NSNotFound ? bundlePath : [bundlePath substringToIndex:app.location + app.length];
                gAppRoot = strdup([root stringByAppendingString:@"/"].fileSystemRepresentation);
                gRebindings[0] = (struct rebinding){"SecItemAdd", (void *)rs_SecItemAdd, (void **)&gRebindUnused[0]};
                gRebindings[1] = (struct rebinding){"SecItemCopyMatching", (void *)rs_SecItemCopyMatching, (void **)&gRebindUnused[1]};
                gRebindings[2] = (struct rebinding){"SecItemUpdate", (void *)rs_SecItemUpdate, (void **)&gRebindUnused[2]};
                gRebindings[3] = (struct rebinding){"SecItemDelete", (void *)rs_SecItemDelete, (void **)&gRebindUnused[3]};
                _dyld_register_func_for_add_image(RSAddImage);
            }
        }
    }
}

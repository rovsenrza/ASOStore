// MAXRelay.dylib — production hook injected into re-signed MAX. After the user logs in,
// it captures what the server-side notification mirror needs — the messenger session token,
// device id, the APNs + VoIP push tokens, the user's own id, and the contact list
// (id -> name + avatar) — and registers them with our relay over HTTPS. Almost read-only: the ONLY
// behaviour it changes is clearing our relay's delivered notifications + the badge when the app
// becomes active (see ClearDeliveredAndBadge). One registration per launch (and on token change).
#import <Foundation/Foundation.h>
#import <CallKit/CallKit.h>
#import <AVFoundation/AVFoundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h>
#import <sqlite3.h>
#import <os/log.h>
#import "fishhook.h"

// Diagnostic logging: NSLog redacts %@ as <private> in the unified log, so emit values through os_log
// with an explicit public format so idevicesyslog shows them during on-device bring-up.
static void RLog(NSString *msg) { os_log(OS_LOG_DEFAULT, "[MAXRelay] %{public}s", msg.UTF8String ?: ""); }

static NSString *const kRelayURL = @"https://www.ruappstore.com/api/v1/mx-relay/register";

static NSString *gApns, *gVoip;
static id gClient;  // the messenger client, kept so we can re-register when mute state changes
static BOOL gKeepAlive;  // cert-less background notifier (silent-audio keepalive + poll), enabled per device by the relay
// The raw cmd 6 (session init) and cmd 19 (login) frames, captured off the wire: the relay
// replays these verbatim to authenticate as the user (their encoding is not reproduced).
static NSData *gFrame6, *gFrame19;
static dispatch_queue_t gQueue;

static NSString *HexFromData(NSData *d) {
    if (![d isKindOfClass:NSData.class]) return nil;
    const unsigned char *b = d.bytes; NSMutableString *s = [NSMutableString stringWithCapacity:d.length * 2];
    for (NSUInteger i = 0; i < d.length; i++) [s appendFormat:@"%02x", b[i]];
    return s;
}

// Reads one object ivar by name through the runtime (no headers needed).
static id IvarObj(id obj, const char *name) {
    Ivar iv = obj ? class_getInstanceVariable(object_getClass(obj), name) : NULL;
    @try { return iv ? object_getIvar(obj, iv) : nil; } @catch (__unused id e) { return nil; }
}

// The messenger client keeps the credentials; the login token lives inside them.
static NSString *LoginToken(id messengerClient) {
    for (const char *k : (const char *[]){ "_messengerCredentials", "_credentials" }) {
        id creds = IvarObj(messengerClient, k);
        id tok = IvarObj(creds, "_loginToken");
        if ([tok isKindOfClass:NSString.class]) return tok;
    }
    return nil;
}

// Contacts (and the own id) come from the app's YapDatabase, which stores each contact as JSON.
static NSArray *ReadContacts(NSNumber **ownId) {
    NSString *base = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) firstObject];
    NSString *db = [base stringByAppendingPathComponent:@"Application Support/database_3.db/app.db"];
    sqlite3 *handle = NULL;
    if (sqlite3_open_v2(db.fileSystemRepresentation, &handle, SQLITE_OPEN_READONLY, NULL) != SQLITE_OK) return nil;

    NSMutableArray *out = [NSMutableArray array];
    sqlite3_stmt *st = NULL;
    if (sqlite3_prepare_v2(handle, "SELECT data FROM database2 WHERE collection IN ('contacts','synced_local_contacts')", -1, &st, NULL) == SQLITE_OK) {
        while (sqlite3_step(st) == SQLITE_ROW) {
            const void *bytes = sqlite3_column_blob(st, 0); int len = sqlite3_column_bytes(st, 0);
            if (!bytes || len <= 0) continue;
            NSData *blob = [NSData dataWithBytes:bytes length:len];
            NSRange a = [blob rangeOfData:[@"{\"" dataUsingEncoding:NSUTF8StringEncoding] options:0 range:NSMakeRange(0, blob.length)];
            NSRange b = [blob rangeOfData:[@"}" dataUsingEncoding:NSUTF8StringEncoding] options:NSDataSearchBackwards range:NSMakeRange(0, blob.length)];
            if (a.location == NSNotFound || b.location == NSNotFound || b.location < a.location) continue;
            NSData *json = [blob subdataWithRange:NSMakeRange(a.location, b.location + 1 - a.location)];
            id o = [NSJSONSerialization JSONObjectWithData:json options:0 error:nil];
            if (![o isKindOfClass:NSDictionary.class]) continue;
            id names = o[@"names"]; NSString *name = nil;
            if ([names isKindOfClass:NSArray.class] && [names count]) {
                id n0 = names[0];
                name = [NSString stringWithFormat:@"%@ %@", n0[@"firstName"] ?: @"", n0[@"lastName"] ?: @""];
                name = [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
            }
            if (o[@"id"] && name.length) [out addObject:@{@"id": o[@"id"], @"name": name, @"avatar": o[@"avatarUrl"] ?: [NSNull null]}];
        }
        sqlite3_finalize(st);
    }
    if (ownId && sqlite3_prepare_v2(handle, "SELECT data FROM database2 WHERE collection='current_user_id' LIMIT 1", -1, &st, NULL) == SQLITE_OK) {
        if (sqlite3_step(st) == SQLITE_ROW) {
            const unsigned char *bytes = sqlite3_column_blob(st, 0); int len = sqlite3_column_bytes(st, 0);
            // msgpack uint32 (0xce) big-endian
            if (bytes && len == 5 && bytes[0] == 0xce)
                *ownId = @((bytes[1] << 24) | (bytes[2] << 16) | (bytes[3] << 8) | bytes[4]);
        }
        sqlite3_finalize(st);
    }
    sqlite3_close(handle);
    return out;
}

// A re-signed MAX build for a single customer is signed per device, so its embedded provisioning
// profile names exactly one device UDID. The relay sends that UDID to the backend to check the
// owner's subscription. (A profile naming several devices — a shared/cohort build — is ambiguous,
// so we send nothing and the relay leaves such installs ungated.)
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

// The REAL code-signed bundle id (com.ruappstore.tg...<team>), read from the embedded provisioning
// profile's Entitlements.application-identifier ("<TEAMID>.com.ruappstore..."), with the team-id
// prefix stripped. The diyorde layer spoofs -[NSBundle bundleIdentifier] to ru.oneme.app, so the
// relay must NOT trust that accessor for which push certificate to use — the signed id here is what
// APNs actually accepts. Falls back to nil (caller then uses mainBundle) if the profile can't be read.
// The actual code-signed bundle id, read straight from the on-disk Info.plist (CFBundleIdentifier) —
// what iOS identifies the installed app by, for our-team (com.ruappstore.tg...) AND for external/
// instant builds (app.<reseller>.aNNN). This bypasses BOTH the diyorde NSBundle spoof (it hooks the
// accessor, not the file) AND a reseller WILDCARD provisioning profile (whose application-identifier
// is "TEAMID.*", not the real bundle). Needed so notification authorization + local banners are scoped
// to the real installed app so iOS creates its Settings → Notifications record and shows the prompt.
static NSString *ReadSignedBundleId(void) {
    @try {
        NSString *bp = [[NSBundle mainBundle] bundlePath];
        NSString *pp = bp ? [bp stringByAppendingPathComponent:@"Info.plist"] : nil;
        NSData *d = pp ? [NSData dataWithContentsOfFile:pp] : nil;
        if (!d) return nil;
        id plist = [NSPropertyListSerialization propertyListWithData:d options:0 format:NULL error:nil];
        id bid = [plist isKindOfClass:NSDictionary.class] ? plist[@"CFBundleIdentifier"] : nil;
        return ([bid isKindOfClass:NSString.class] && [(NSString *)bid length]) ? bid : nil;
    } @catch (__unused id e) { return nil; }
}

static NSString *ReadRealBundleId(void) {
    NSString *sb = ReadSignedBundleId();   // the on-disk CFBundleIdentifier is the most reliable source
    if (sb.length) return sb;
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
    id ent = [plist isKindOfClass:NSDictionary.class] ? plist[@"Entitlements"] : nil;
    id appId = [ent isKindOfClass:NSDictionary.class] ? ent[@"application-identifier"] : nil;
    if (![appId isKindOfClass:NSString.class]) return nil;
    NSRange dot = [appId rangeOfString:@"."];
    return dot.location == NSNotFound ? nil : [appId substringFromIndex:dot.location + 1];
}

// Reads a MessagePack int that follows the marker at p (fixint / int8..int64, signed/unsigned).
static BOOL MPInt(const uint8_t *b, NSUInteger len, NSUInteger p, long long *out) {
    if (p >= len) return NO;
    uint8_t c = b[p];
    if (c <= 0x7f) { *out = c; return YES; }                 // positive fixint
    if (c >= 0xe0) { *out = (int8_t)c; return YES; }          // negative fixint
    int n; BOOL sign;
    switch (c) {
        case 0xcc: n = 1; sign = NO; break;  case 0xcd: n = 2; sign = NO; break;
        case 0xce: n = 4; sign = NO; break;  case 0xcf: n = 8; sign = NO; break;
        case 0xd0: n = 1; sign = YES; break; case 0xd1: n = 2; sign = YES; break;
        case 0xd2: n = 4; sign = YES; break; case 0xd3: n = 8; sign = YES; break;
        default: return NO;
    }
    if (p + 1 + n > len) return NO;
    unsigned long long v = 0;
    for (int i = 0; i < n; i++) v = (v << 8) | b[p + 1 + i];
    *out = sign ? (long long)((n == 8) ? v : (unsigned long long)((v ^ (1ULL << (8 * n - 1))) - (1ULL << (8 * n - 1)))) : (long long)v;
    return YES;
}

// Finds the MessagePack value that follows a fixstr key (`0xa0|len` + name), returns its offset.
static BOOL MPFind(const uint8_t *b, NSUInteger len, const char *key, NSUInteger *valueAt) {
    size_t kl = strlen(key);
    if (kl == 0 || kl > 31) return NO;
    uint8_t marker = (uint8_t)(0xa0 | kl);
    for (NSUInteger i = 0; i + 1 + kl <= len; i++) {
        if (b[i] == marker && memcmp(b + i + 1, key, kl) == 0) { *valueAt = i + 1 + kl; return YES; }
    }
    return NO;
}

// Reads the MessagePack string (fixstr / str8 / str16) at p.
static NSString *MPStrAt(const uint8_t *b, NSUInteger len, NSUInteger p) {
    if (p >= len) return nil;
    uint8_t c = b[p]; NSUInteger n, st;
    if (c >= 0xa0 && c <= 0xbf) { n = c & 0x1f; st = p + 1; }
    else if (c == 0xd9) { if (p + 1 >= len) return nil; n = b[p + 1]; st = p + 2; }
    else if (c == 0xda) { if (p + 2 >= len) return nil; n = (b[p + 1] << 8) | b[p + 2]; st = p + 3; }
    else return nil;
    if (st + n > len) return nil;
    return [[NSString alloc] initWithBytes:b + st length:n encoding:NSUTF8StringEncoding];
}

// Chats the user has muted: the relay must not push a notification for them. MAX keeps per-chat
// notification settings in YapDatabase collection `chats_config` (OKMChatConfig) as MessagePack.
// A chat is muted when `dontDisturbUntil` is -1 (muted forever) or a timestamp still in the future
// (timed mute: 1 h / 4 h / a day). `chatPk` is "server-<id>" (negative ids keep their sign, e.g.
// "server--80274928111638"). Returns the muted chat ids. Dialog, group and channel alike.
static NSArray *ReadMutedChats(void) {
    NSString *base = [NSSearchPathForDirectoriesInDomains(NSLibraryDirectory, NSUserDomainMask, YES) firstObject];
    NSString *db = [base stringByAppendingPathComponent:@"Application Support/database_3.db/app.db"];
    sqlite3 *handle = NULL;
    if (sqlite3_open_v2(db.fileSystemRepresentation, &handle, SQLITE_OPEN_READONLY, NULL) != SQLITE_OK) return nil;

    long long nowS = (long long)time(NULL), nowMs = nowS * 1000;
    NSMutableArray *out = [NSMutableArray array];
    sqlite3_stmt *st = NULL;
    if (sqlite3_prepare_v2(handle, "SELECT data FROM database2 WHERE collection='chats_config'", -1, &st, NULL) == SQLITE_OK) {
        while (sqlite3_step(st) == SQLITE_ROW) {
            const uint8_t *b = sqlite3_column_blob(st, 0); NSUInteger len = sqlite3_column_bytes(st, 0);
            if (!b || len == 0) continue;
            NSUInteger at; long long dnd = 0;
            if (!MPFind(b, len, "dontDisturbUntil", &at) || !MPInt(b, len, at, &dnd)) continue;
            BOOL muted = (dnd == -1)
                || (dnd > 0 && dnd < 100000000000LL && dnd > nowS)      // seconds, still in the future
                || (dnd >= 100000000000LL && dnd > nowMs);              // milliseconds, still in the future
            if (!muted) continue;
            NSString *pk = MPFind(b, len, "chatPk", &at) ? MPStrAt(b, len, at) : nil;
            NSRange dash = [pk rangeOfString:@"-"];                     // split off the "server" prefix
            if (dash.location == NSNotFound) continue;
            long long cid = [[pk substringFromIndex:dash.location + 1] longLongValue];
            if (cid != 0) [out addObject:@(cid)];
        }
        sqlite3_finalize(st);
    }
    sqlite3_close(handle);
    return out;
}

static void StartKeepAliveAndPoll(void);  // fwd: enabled by the register response (external users)
static void Register(id messengerClient, BOOL active) {
    dispatch_async(gQueue, ^{
        @autoreleasepool {
            @try {
                NSString *token = LoginToken(messengerClient);
                id creds = IvarObj(messengerClient, "_messengerCredentials") ?: IvarObj(messengerClient, "_credentials");
                NSString *deviceId = IvarObj(creds, "_deviceId") ?: IvarObj(creds, "_syntheticDeviceId");
                if (!token || !gFrame19) return;  // need the login token and the captured auth frame
                NSNumber *ownId = nil;
                NSArray *contacts = ReadContacts(&ownId);

                NSMutableDictionary *body = [NSMutableDictionary dictionary];
                body[@"loginToken"] = token;
                if (deviceId) body[@"deviceId"] = deviceId;
                if (ownId) body[@"userId"] = ownId;
                if (gApns) body[@"apnsToken"] = gApns;
                if (gVoip) body[@"voipToken"] = gVoip;
                if (contacts) body[@"contacts"] = contacts;
                NSString *udid = ReadProvisionedUDID();
                if (udid) body[@"udid"] = udid;            // ties the mirror to a subscription
                NSArray *muted = ReadMutedChats();
                if (muted) body[@"muted"] = muted;          // chats the relay must not push
                // Use the real code-signed id (not the spoofed NSBundle one) so the relay selects the
                // matching APNs push certificate; fall back to mainBundle only if the profile is unreadable.
                body[@"bundleId"] = ReadRealBundleId() ?: ([[NSBundle mainBundle] bundleIdentifier] ?: @"");
                // active=YES marks a foreground (didBecomeActive) register: the relay resets this
                // device's unread badge counter to 0 (the user is reading). Carried in _reg_sig so it
                // is never dropped as an idempotent re-register, so every app-open resets the count.
                body[@"active"] = @(active);
                if (gFrame6) body[@"frame6"] = [gFrame6 base64EncodedStringWithOptions:0];
                if (gFrame19) body[@"frame19"] = [gFrame19 base64EncodedStringWithOptions:0];

                NSData *payload = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
                if (!payload) return;
                NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:kRelayURL]];
                req.HTTPMethod = @"POST";
                [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
                req.HTTPBody = payload;
                [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *r, NSError *e) {
                    NSLog(@"[MAXRelay] registered (%lu contacts) -> %ld", (unsigned long)contacts.count,
                          (long)[(NSHTTPURLResponse *)r statusCode]);
                    // The relay enables the cert-less background notifier only for external (instant-cert)
                    // devices that cannot receive APNs; our-team users get keepAlive=false and are untouched.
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

// Capture the raw outgoing frames (Network.framework) to grab the cmd 6 / cmd 19 login frames.
// Frame header: 0a | dir | seq(2) | opcode(2 BE) | flag | len(3). We keep the first of each.
typedef void *nw_connection_t; typedef void *nw_content_context_t; typedef void *nw_error_t;
static void (*orig_nw_connection_send)(nw_connection_t, dispatch_data_t, nw_content_context_t, bool, void (^)(nw_error_t));
static void my_nw_connection_send(nw_connection_t c, dispatch_data_t content, nw_content_context_t ctx, bool complete, void (^comp)(nw_error_t)) {
    @try {
        if (content && (!gFrame6 || !gFrame19)) {
            const void *buf = NULL; size_t sz = 0;
            dispatch_data_t mapped = dispatch_data_create_map(content, &buf, &sz);
            if (buf && sz >= 10) {
                const unsigned char *p = buf;
                if (p[0] == 0x0a) {
                    unsigned opcode = (p[4] << 8) | p[5];
                    if (opcode == 6 && !gFrame6) gFrame6 = [NSData dataWithBytes:buf length:sz];
                    if (opcode == 19 && !gFrame19) gFrame19 = [NSData dataWithBytes:buf length:sz];
                }
            }
            (void)mapped;
        }
    } @catch (__unused id e) {}
    orig_nw_connection_send(c, content, ctx, complete, comp);
}

#define ORIG(name, ret, ...) static ret (*name)(id, SEL, ##__VA_ARGS__)

ORIG(o_apns, void, id, NSData *);
static void h_apns(id self, SEL _cmd, id app, NSData *token) { gApns = HexFromData(token); o_apns(self, _cmd, app, token); }

ORIG(o_voip, void, id);
static void h_voip(id self, SEL _cmd, id token) { if ([token isKindOfClass:NSData.class]) gVoip = HexFromData(token); o_voip(self, _cmd, token); }

ORIG(o_loginResp, void, id);
static void h_loginResp(id self, SEL _cmd, id resp) { o_loginResp(self, _cmd, resp); gClient = self; Register(self, NO); }

// Diagnostic: log when MAX's own notification-response handler fires, with the action id, the chat id
// (userInfo["mc"]) and any typed reply text, so we can tell whether a reply reaches MAX's send path.
ORIG(o_onresp, void, id, id, id);
static void h_onresp(id self, SEL _cmd, id center, id response, id completion) {
    BOOL isReply = NO;
    @try {
        id actionId = ((id (*)(id, SEL))objc_msgSend)(response, sel_registerName("actionIdentifier"));
        id text = [response respondsToSelector:sel_registerName("userText")]
                  ? ((id (*)(id, SEL))objc_msgSend)(response, sel_registerName("userText")) : nil;
        isReply = [actionId isKindOfClass:NSString.class]
                  && [(NSString *)actionId isEqualToString:@"answerAction"]
                  && [text isKindOfClass:NSString.class] && [(NSString *)text length] > 0;
    } @catch (__unused id e) {}
    // Let MAX's own handler create the OKMPushReplyTask (it reads userInfo["mc"] + the typed text).
    o_onresp(self, _cmd, center, response, completion);
    // iOS launches us only briefly in the background to handle the response, and a re-signed MAX does
    // not auto-connect its messenger socket there — so the reply task sits unsent ("not connected").
    // Force the session up; OKMPushReplyTask retries on connect and then actually transmits the reply.
    if (isReply && gClient) {
        @try {
            for (const char *sel : (const char *[]){ "connectIfNeeded", "connect", "reconnectIfNeeded" }) {
                SEL s = sel_registerName(sel);
                if ([gClient respondsToSelector:s]) {
                    ((void (*)(id, SEL))objc_msgSend)(gClient, s);
                    RLog([NSString stringWithFormat:@"reply: forced %s to flush send", sel]);
                    break;
                }
            }
        } @catch (__unused id e) {}
    }
}

// --- Call-audio route TRACE (diagnostic) -----------------------------------------------------------
// The reported bug: a call answered while MAX is backgrounded comes up on the loudspeaker and the
// speaker can't be turned off; opening MAX cuts the audio. Statically the route for a call (OKM
// category 5) is just whatever enableSpeaker was passed; we need to see the live sequence during a
// real backgrounded call. These hooks log the actual category/mode/route calls and pass through.
ORIG(o_callActive, void, id, bool, id);
static void h_callActive(id self, SEL _cmd, id player, bool spk, id completion) {
    RLog([NSString stringWithFormat:@"AUDIO setCallActiveWithPlayer enableSpeaker=%d", spk]);
    o_callActive(self, _cmd, player, spk, completion);
}
ORIG(o_setActiveCat, void, unsigned long long, id, id, id);
static void h_setActiveCat(id self, SEL _cmd, unsigned long long cat, id player, id spkNum, id completion) {
    RLog([NSString stringWithFormat:@"AUDIO _setActiveWithCategory=%llu enableSpeaker=%@", cat, spkNum]);
    o_setActiveCat(self, _cmd, cat, player, spkNum, completion);
}
ORIG(o_routeSpk, void, bool, id);
static void h_routeSpk(id self, SEL _cmd, bool spk, id completion) {
    RLog([NSString stringWithFormat:@"AUDIO _setDefaultAudioRouteToSpeaker=%d", spk]);
    o_routeSpk(self, _cmd, spk, completion);
}
ORIG(o_ovrEar, void, bool);
static void h_ovrEar(id self, SEL _cmd, bool ear) {
    RLog([NSString stringWithFormat:@"AUDIO setShouldOverrideToEarForVoicePlayback=%d", ear]);
    o_ovrEar(self, _cmd, ear);
}
// AVAudioSession: the actual system route/category calls.
ORIG(o_avOverride, bool, unsigned long long, id *);
static bool h_avOverride(id self, SEL _cmd, unsigned long long port, id *err) {
    RLog([NSString stringWithFormat:@"AVAudioSession overrideOutputAudioPort=%llu (1=speaker)", port]);
    return o_avOverride(self, _cmd, port, err);
}
ORIG(o_avCat, bool, id, id, unsigned long long, id *);
static bool h_avCat(id self, SEL _cmd, id cat, id mode, unsigned long long opts, id *err) {
    RLog([NSString stringWithFormat:@"AVAudioSession setCategory=%@ mode=%@ opts=%llu", cat, mode, opts]);
    return o_avCat(self, _cmd, cat, mode, opts, err);
}

// --- Incoming-call audio for a CLOSED/backgrounded app --------------------------------------------
// The bug: when MAX is not open and a call comes in, the call connects but neither side hears audio;
// when MAX is open it works. A cold/background launch from a VoIP push never gets its voice I/O unit
// running — AUIOClient_StartIO fails 'what' until the app is foregrounded (device log 2026-11-03:
// speaker engine starts, but the mic/voice unit only starts ~25s later when the app comes forward).
// This re-instates the fix that was device-confirmed working 2026-10-21 but was lost in a later
// rebuild: watch all CallKit calls; when a NON-outgoing call connects, force the app's own
// AVAudioSession into the call configuration and activate it, retried to win against MAX's resets.
// Mode VoiceChat WITHOUT DefaultToSpeaker => earpiece (also fixes "call opens on loudspeaker and the
// speaker can't be turned off"); the user can still switch to speaker from the CallKit UI.
static void ForceCallAudioActive(NSString *why) {
    @try {
        AVAudioSession *s = [AVAudioSession sharedInstance];
        NSError *e1 = nil, *e2 = nil;
        [s setCategory:AVAudioSessionCategoryPlayAndRecord
                  mode:AVAudioSessionModeVoiceChat
               options:AVAudioSessionCategoryOptionAllowBluetooth
                 error:&e1];
        [s setActive:YES withOptions:0 error:&e2];
        RLog([NSString stringWithFormat:@"AUDIO force(%@) cat=%@ setActiveErr=%@", why, e1 ?: @"ok", e2 ?: @"ok"]);
    } @catch (__unused id e) {}
}

// CXCallObserver sees EVERY call on the device (cellular, WhatsApp, Telegram...), not just MAX's.
// Forcing MAX's audio session on someone else's call fights that app for the route (logged errors
// 561017449 '!pri'). So remember the UUIDs MAX itself reports to CallKit and act only on those.
static NSMutableSet<NSUUID *> *gMaxCallUUIDs;
static void RememberMaxCall(NSUUID *u) {
    if (!u) return;
    @synchronized (gMaxCallUUIDs) {
        if (gMaxCallUUIDs.count > 32) [gMaxCallUUIDs removeAllObjects];
        [gMaxCallUUIDs addObject:u];
    }
}
static BOOL IsMaxCall(NSUUID *u) {
    if (!u) return NO;
    @synchronized (gMaxCallUUIDs) { return [gMaxCallUUIDs containsObject:u]; }
}
static IMP o_reportIncoming;
static void h_reportIncoming(id self, SEL _cmd, NSUUID *uuid, id update, id completion) {
    RememberMaxCall(uuid);
    ((void (*)(id, SEL, NSUUID *, id, id))o_reportIncoming)(self, _cmd, uuid, update, completion);
}

@interface MXCallAudio : NSObject <CXCallObserverDelegate>
@end
@implementation MXCallAudio
- (void)callObserver:(CXCallObserver *)observer callChanged:(CXCall *)call {
    if (call.isOutgoing || call.hasEnded || !call.hasConnected) return;
    if (!IsMaxCall(call.UUID)) { RLog(@"AUDIO connected call is not MAX's -> leave audio alone"); return; }
    RLog(@"AUDIO incoming call connected -> forcing call audio active");
    // MAX keeps re-configuring its session as the call sets up; re-apply so one application wins and
    // the voice unit starts even though the app launched cold in the background.
    for (int i = 0; i < 10; i++) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(i * 0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            ForceCallAudioActive([NSString stringWithFormat:@"+%.1fs", i * 0.4]);
        });
    }
}
@end
static CXCallObserver *gCallObserver;
static MXCallAudio *gCallAudio;
static void InstallCallAudioObserver(void) {
    @try {
        gMaxCallUUIDs = [NSMutableSet set];
        gCallAudio = [MXCallAudio new];
        gCallObserver = [CXCallObserver new];
        [gCallObserver setDelegate:gCallAudio queue:dispatch_get_main_queue()];
        RLog(@"AUDIO CXCallObserver installed");
    } @catch (__unused id e) {}
}

static void Swizzle(const char *cls, const char *sel, IMP repl, void *slot) {
    Class c = objc_getClass(cls); if (!c) return;
    Method m = class_getInstanceMethod(c, sel_registerName(sel)); if (!m) return;
    *(IMP *)slot = method_getImplementation(m);
    method_setImplementation(m, repl);
}

// --- Notification-permission UI (the false "Enable Notifications" banner + "!" badges) ------------
// MAX reads iOS notification authorization through the DEFAULT UNUserNotificationCenter, which the
// diyorde bundle spoof binds to ru.oneme.app (not our signed com.ruappstore), so it always reads
// notDetermined and shows the purple "Enable Notifications" banner, the red "!" on the Settings tab +
// the "Notifications and Sounds" row, and "Enable All Notifications" OFF — even after the user enables
// notifications in iOS Settings (our relay-driven push honours them). Force the two getters that drive
// that UI. IMPORTANT return types (verified in the Mach-O objc metadata, a wrong type crashes):
//   PushPermissionBannerService.isPushEnabled is `T@"NSNumber"` (boxed Bool) -> return @YES, NOT a raw
//     BOOL (a raw YES is read as an object pointer 0x1 and objc_retain()'d -> EXC_BAD_ACCESS).
//   OMNotificationsSettings.areNotificationsEnabled is `TB` (real BOOL) -> return YES.
static id   h_isPushEnabled(__unused id self, __unused SEL _cmd) { return @YES; }
static BOOL h_notifsEnabled(__unused id self, __unused SEL _cmd) { return YES; }
static IMP  o_isPushEnabled, o_notifsEnabled;  // unused; Swizzle needs a slot

// --- Feature gates (compose attach button, polls, web-apps) --------------------------------------
// The shipped MAX build hides features that EXIST in the binary and that its oneme.ru backend already
// supports, behind client-side gate getters. Statically (base 26.35.0/7127):
//   -[OKMOneChatRouter isAttachButtonEnabled]        = CONST `mov w0,#0;ret`  -> attach "+" sheet hidden
//   -[OKMChatHandler canCreatePolls]                 = logic (chat-type/config) -> poll item hidden
//   -[OMComposeContainerViewModel isWebAppEnabled]   = logic (config)           -> web-app button hidden
// All three return a C BOOL (value in a w-register, not an object), so returning a raw YES is safe here
// (unlike isPushEnabled above, which is a boxed NSNumber). -[OMChatSendoutViewModel canShowDocumentsPicker]
// is already CONST YES, so once the attach sheet is reachable, file/document sending works unchanged.
// Forcing these surfaces the real features; the backend is shared with builds that ship them enabled.
static BOOL h_true(__unused id self, __unused SEL _cmd) { return YES; }
static IMP  o_attachBtn, o_canPolls, o_webApp;  // unused; Swizzle needs a slot

// MAX's own read->removeDeliveredNotifications cleanup only tracks notifications it posted from its
// own message store; the banners OUR relay posts are not in that store, so MAX never clears them and
// they pile up after the user has read the chat (customer complaint: the notification stays after you
// open it). When the user opens MAX (app becomes active) clear the delivered banners and reset the
// badge — the unread state still lives in-app. Done via the runtime so we link no extra framework.
// (This is the one place the hook is not purely read-only; everything else only observes.)
static id RealScopedCenter(void);  // fwd: badge/delivered state lives under the REAL signed bundle
static void ClearDeliveredAndBadge(void) {
    @try {
        Class unc = NSClassFromString(@"UNUserNotificationCenter");
        if (unc) {
            // MUST use the real-bundle-scoped center, not the default one: the diyorde bundle spoof
            // binds the default currentNotificationCenter to ru.oneme.app, so removeAllDelivered /
            // setBadgeCount:0 there clear the SPOOFED bundle's state and the real signed app's icon
            // badge stays frozen at whatever MAX last set (observed stuck on "1"). The real-scoped
            // center (same SPI as getNotificationSettings hook) actually clears the installed app.
            id center = RealScopedCenter();
            if (center) {
                ((void (*)(id, SEL))objc_msgSend)(center, sel_registerName("removeAllDeliveredNotifications"));
                SEL setBadge = sel_registerName("setBadgeCount:withCompletionHandler:");  // iOS 16+, no UIKit
                if ([center respondsToSelector:setBadge])
                    ((void (*)(id, SEL, long, id))objc_msgSend)(center, setBadge, 0, (id)nil);
            }
        }
        Class ua = NSClassFromString(@"UIApplication");  // older-iOS badge reset
        if (ua) {
            id app = ((id (*)(id, SEL))objc_msgSend)((id)ua, sel_registerName("sharedApplication"));
            if (app) ((void (*)(id, SEL, long))objc_msgSend)(app, sel_registerName("setApplicationIconBadgeNumber:"), 0);
        }
    } @catch (__unused id e) {}
}

// --- Force a remote-notification token under the REAL signed bundle --------------------------------
// The diyorde layer spoofs -[NSBundle bundleIdentifier] to ru.oneme.app so MAX's keychain + account
// logic keep working. A side effect: MAX asks iOS for a remote-notification token as ru.oneme.app
// while the binary is code-signed com.ruappstore..., iOS refuses the mismatch, and the app never gets
// an alert (APNs) token — so the relay stores apns=False and our banners can never be delivered
// (calls still work because the VoIP/PushKit token is issued on a separate path). We must NOT undo the
// bundle spoof (that breaks login), so instead we register for remote notifications ourselves: the
// token iOS hands back is bound to the code signature (com.ruappstore...), not to NSBundle, so it is
// the correct token regardless of the spoof. We also request alert authorization so the banner shows,
// and capture the token from the app delegate (whichever path delivers it).
static void CaptureApns(NSData *token) {
    NSString *hex = HexFromData(token);
    if (hex.length) {
        BOOL changed = ![hex isEqualToString:gApns];
        gApns = hex;
        NSLog(@"[MAXRelay] apns token captured (%lu bytes)", (unsigned long)hex.length / 2);
        if (changed && gClient) Register(gClient, NO);  // re-register so the relay stores the real token
    }
}

static void (*o_del_apns)(id, SEL, id, id);
static void h_del_apns(id self, SEL _cmd, id app, NSData *token) {
    CaptureApns(token);
    if (o_del_apns) o_del_apns(self, _cmd, app, token);
}
static void h_del_apns_added(id self, SEL _cmd, id app, NSData *token) { (void)self; (void)app; CaptureApns(token); }

static void (*o_del_fail)(id, SEL, id, id);
static void h_del_fail(id self, SEL _cmd, id app, id err) {
    NSLog(@"[MAXRelay] remote registration FAILED: %@", err);
    if (o_del_fail) o_del_fail(self, _cmd, app, err);
}

// The diyorde layer spoofs -[NSBundle bundleIdentifier] to ru.oneme.app, so the DEFAULT
// currentNotificationCenter is bound to a bundle that is not the installed app: requesting
// authorization or reading settings there is a no-op (status notDetermined, UNErrorDomain
// Code=1) and iOS never creates a Notifications record for the real app — the user sees no
// "Уведомления" row in Settings and cannot enable it, so banners never show. A center created
// explicitly for the REAL signed bundle (the SPI extensions use) talks to the real app's
// record instead; getNotificationSettings / setNotificationCategories / requestAuthorization
// all take effect on the installed app. Falls back to the default center if the SPI is absent.
static id RealScopedCenter(void) {
    Class cCenter = NSClassFromString(@"UNUserNotificationCenter");
    if (!cCenter) return nil;
    id center = ((id (*)(id, SEL))objc_msgSend)((id)cCenter, sel_registerName("currentNotificationCenter"));
    NSString *realBundle = ReadRealBundleId();
    SEL initWB = sel_registerName("initWithBundleIdentifier:");
    if (realBundle && [cCenter instancesRespondToSelector:initWB]) {
        id raw = ((id (*)(id, SEL))objc_msgSend)((id)cCenter, sel_registerName("alloc"));
        id realCenter = ((id (*)(id, SEL, id))objc_msgSend)(raw, initWB, realBundle);
        if (realCenter) return realCenter;
    }
    return center;
}

// Root fix for the false "Enable Notifications" banner / "!" badges / "Enable All Notifications" OFF
// (native PushPermissionBannerService AND diyorde's OKMInAppBannerPresenter both gate on this): MAX
// asks UNUserNotificationCenter for the authorization status, but the diyorde bundle spoof binds the
// default center to ru.oneme.app, which is always notDetermined -> MAX thinks notifications are off
// even though the user enabled them for the real signed app. Answer every getNotificationSettings
// query from the REAL-bundle-scoped center (authorized), by invoking the ORIGINAL implementation on a
// real-scoped center (never the swizzled selector, so no recursion). Cached so we don't alloc per call.
static id gRealCenterForSettings;
static void (*o_getSettings)(id, SEL, id);
static void h_getSettings(id self, SEL _cmd, id handler) {
    @try {
        if (!gRealCenterForSettings) {
            id rc = RealScopedCenter();
            // Only adopt a center that is genuinely real-bundle-scoped (not the default fallback).
            Class cCenter = NSClassFromString(@"UNUserNotificationCenter");
            id def = cCenter ? ((id (*)(id, SEL))objc_msgSend)((id)cCenter, sel_registerName("currentNotificationCenter")) : nil;
            if (rc && rc != def) gRealCenterForSettings = rc;
        }
        if (gRealCenterForSettings) { o_getSettings(gRealCenterForSettings, _cmd, handler); return; }
    } @catch (__unused id e) {}
    o_getSettings(self, _cmd, handler);
}

static void ForceRemoteRegistration(void) {
    @try {
        Class ua = NSClassFromString(@"UIApplication"); if (!ua) return;
        id app = ((id (*)(id, SEL))objc_msgSend)((id)ua, sel_registerName("sharedApplication"));
        if (!app) return;

        // Capture the device token from the app delegate's callback (hook it, or add it if absent).
        id del = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("delegate"));
        if (del) {
            Class dc = object_getClass(del);
            SEL reg = sel_registerName("application:didRegisterForRemoteNotificationsWithDeviceToken:");
            Method m = class_getInstanceMethod(dc, reg);
            if (m) { o_del_apns = (void *)method_getImplementation(m); method_setImplementation(m, (IMP)h_del_apns); }
            else   { class_addMethod(dc, reg, (IMP)h_del_apns_added, "v@:@@"); }
            SEL fail = sel_registerName("application:didFailToRegisterForRemoteNotificationsWithError:");
            Method mf = class_getInstanceMethod(dc, fail);
            if (mf) { o_del_fail = (void *)method_getImplementation(mf); method_setImplementation(mf, (IMP)h_del_fail); }
            else    { class_addMethod(dc, fail, (IMP)h_del_fail, "v@:@@"); }
        }

        // Ask for alert authorization so our banners are shown (a no-op if already decided), and log
        // the current status so we can see on-device whether permission is the blocker. This MUST go
        // through a center scoped to the REAL signed bundle: on the default (spoofed) center the request
        // never reaches the installed app, so iOS creates no Notifications entry and the user has no
        // toggle to enable — the exact symptom of "no notifications and no Уведомления row in Settings".
        {
            id center = RealScopedCenter();
            if (center) {
                // Block-typed locals so ARC heap-copies them (both escape: the callbacks run async).
                void (^settingsCb)(id) = ^(id settings) { @try {
                    long st = ((long (*)(id, SEL))objc_msgSend)(settings, sel_registerName("authorizationStatus"));
                    NSLog(@"[MAXRelay] notification authorization status = %ld (0=notDetermined 1=denied 2=authorized)", st);
                } @catch (__unused id e) {} };
                void (^authCb)(BOOL, id) = ^(BOOL granted, id err) {
                    NSLog(@"[MAXRelay] auth requested -> granted=%d err=%@", granted, err); };
                ((void (*)(id, SEL, id))objc_msgSend)(center,
                    sel_registerName("getNotificationSettingsWithCompletionHandler:"), settingsCb);
                ((void (*)(id, SEL, unsigned long, id))objc_msgSend)(center,
                    sel_registerName("requestAuthorizationWithOptions:completionHandler:"), 7UL /* alert|badge|sound */, authCb);
            }
        }

        // Register on the main thread; the token arrives asynchronously at the delegate callback above.
        dispatch_async(dispatch_get_main_queue(), ^{ @try {
            id a = ((id (*)(id, SEL))objc_msgSend)((id)ua, sel_registerName("sharedApplication"));
            ((void (*)(id, SEL))objc_msgSend)(a, sel_registerName("registerForRemoteNotifications"));
            NSLog(@"[MAXRelay] registerForRemoteNotifications called (real bundle = %@)", ReadRealBundleId());
        } @catch (__unused id e) {} });
    } @catch (__unused id e) {}
}

// --- Register the message notification categories so the in-banner Reply button appears -----------
// MAX's own OKMPushServiceRegister builds three categories — "Message" (dialog) with a text-input
// "answerAction", "ChatMessage" (group) with answer + "muteAction", "ChannelMessage" with mute — and
// its delegate handler (_handleNotificationAction:userInfo:userTypedText:) reads userInfo["mc"] as the
// chat id and sends the typed reply via OKMPushReplyTask. Our relay push already carries category +
// "mc" in exactly that shape. But in the re-signed build MAX never runs its category registration
// (its gated setup is skipped), so iOS attaches no action buttons and no reply appears. We register
// the same categories (identical identifiers, so MAX's handler still fires), merged with whatever is
// already registered so call/other categories are left intact.
static void RegisterReplyCategories(void) {
    @try {
        Class cCat = NSClassFromString(@"UNNotificationCategory");
        Class cAct = NSClassFromString(@"UNNotificationAction");
        Class cText = NSClassFromString(@"UNTextInputNotificationAction");
        Class cCenter = NSClassFromString(@"UNUserNotificationCenter");
        if (!cCat || !cAct || !cText || !cCenter) return;

        // The diyorde layer spoofs the main bundle id to ru.oneme.app, so the DEFAULT
        // currentNotificationCenter is scoped to the wrong (not-installed) app: setNotificationCategories
        // there silently no-ops — which is why no action button is attached. RealScopedCenter() binds to
        // the REAL signed bundle (SPI used by extensions) so categories/authorization take effect.
        id center = RealScopedCenter();
        if (!center) return;
        RLog([NSString stringWithFormat:@"NSBundle.id(spoofed)=%@ real=%@",
              [[NSBundle mainBundle] bundleIdentifier], ReadRealBundleId()]);

        // Identifiers MUST match MAX's own ("answerAction"/"muteAction") so its handler recognises them.
        // options=0: reply stays in the background (do NOT foreground the app). MAX's own handler runs
        // connectIfNeeded + a background task and sends via signalForSendMessageWithText:toChatWithId:,
        // and our h_onresp also forces the session up, so the reply transmits without opening MAX.
        id answer = ((id (*)(id, SEL, id, id, unsigned long, id, id))objc_msgSend)((id)cText,
            sel_registerName("actionWithIdentifier:title:options:textInputButtonTitle:textInputPlaceholder:"),
            @"answerAction", @"Ответить", 0UL, @"Отправить", @"");
        id mute = ((id (*)(id, SEL, id, id, unsigned long))objc_msgSend)((id)cAct,
            sel_registerName("actionWithIdentifier:title:options:"), @"muteAction", @"Без звука", 0UL);

        SEL mk = sel_registerName("categoryWithIdentifier:actions:intentIdentifiers:options:");
        id catMsg  = ((id (*)(id, SEL, id, id, id, unsigned long))objc_msgSend)((id)cCat, mk, @"Message",        @[answer],       @[], 0UL);
        id catChat = ((id (*)(id, SEL, id, id, id, unsigned long))objc_msgSend)((id)cCat, mk, @"ChatMessage",    @[answer, mute], @[], 0UL);
        id catChan = ((id (*)(id, SEL, id, id, id, unsigned long))objc_msgSend)((id)cCat, mk, @"ChannelMessage", @[mute],         @[], 0UL);
        NSArray *ours = @[catMsg, catChat, catChan];

        void (^getCb)(id) = ^(id existing) { @try {
            NSMutableSet *set = [NSMutableSet set];
            NSMutableSet *ids = [NSMutableSet set];
            for (id c in ours) {
                [set addObject:c];
                id cid = ((id (*)(id, SEL))objc_msgSend)(c, sel_registerName("identifier"));
                if (cid) [ids addObject:cid];
            }
            for (id c in existing) {  // keep MAX's other categories (calls, etc.); ours win on identifier
                id cid = ((id (*)(id, SEL))objc_msgSend)(c, sel_registerName("identifier"));
                if (!cid || ![ids containsObject:cid]) [set addObject:c];
            }
            ((void (*)(id, SEL, id))objc_msgSend)(center, sel_registerName("setNotificationCategories:"), set);
            RLog([NSString stringWithFormat:@"setNotificationCategories count=%lu", (unsigned long)set.count]);
            // Read back what actually stuck, so we can see if the spoof scoped it to the wrong app.
            void (^back)(id) = ^(id cats) { @try {
                NSMutableArray *desc = [NSMutableArray array];
                for (id c in cats) {
                    id cid = ((id (*)(id, SEL))objc_msgSend)(c, sel_registerName("identifier"));
                    id acts = ((id (*)(id, SEL))objc_msgSend)(c, sel_registerName("actions"));
                    [desc addObject:[NSString stringWithFormat:@"%@(%lu)", cid, (unsigned long)[acts count]]];
                }
                RLog([NSString stringWithFormat:@"readback categories: %@", [desc componentsJoinedByString:@","]]);
            } @catch (__unused id e) {} };
            ((void (*)(id, SEL, id))objc_msgSend)(center, sel_registerName("getNotificationCategoriesWithCompletionHandler:"), back);
            // Authorization status, public.
            void (^setg)(id) = ^(id st) { @try {
                long a = ((long (*)(id, SEL))objc_msgSend)(st, sel_registerName("authorizationStatus"));
                RLog([NSString stringWithFormat:@"authorizationStatus(readback)=%ld", a]);
            } @catch (__unused id e) {} };
            ((void (*)(id, SEL, id))objc_msgSend)(center, sel_registerName("getNotificationSettingsWithCompletionHandler:"), setg);
        } @catch (__unused id e) {} };
        ((void (*)(id, SEL, id))objc_msgSend)(center, sel_registerName("getNotificationCategoriesWithCompletionHandler:"), getCb);

        // Log whether MAX's push handler is wired as the center delegate (it must be, to send the reply).
        id del = ((id (*)(id, SEL))objc_msgSend)(center, sel_registerName("delegate"));
        RLog([NSString stringWithFormat:@"UNUserNotificationCenter delegate = %@",
              del ? NSStringFromClass(object_getClass(del)) : @"(nil)"]);
    } @catch (__unused id e) {}
}

// Force on the client-side gates that hide the compose attach "+" sheet and the poll item. Both getters
// return a C BOOL, so h_true is safe. Idempotent: re-running just re-asserts YES. Called from the
// constructor and again on app-active (the chat-UI class may register lazily).
static void ForceFeatureGates(void) {
    Swizzle("OKMOneChatRouter", "isAttachButtonEnabled", (IMP)h_true, &o_attachBtn);
    Swizzle("OKMChatHandler", "canCreatePolls", (IMP)h_true, &o_canPolls);
    RLog([NSString stringWithFormat:@"feature gates: OKMOneChatRouter=%d OKMChatHandler=%d",
          objc_getClass("OKMOneChatRouter") != NULL, objc_getClass("OKMChatHandler") != NULL]);
}

// ===== Cert-less background notifications (external / instant-cert users) =========================
// An externally-signed MAX (reseller instant cert) never gets an APNs alert token for its bundle, so
// the server mirror can push nothing — banners never arrive. When the relay's /register response says
// keepAlive, we instead keep MAX alive in the background with a silent audio session and poll the
// relay for pending messages, which we raise as LOCAL notifications on the real-bundle center (no push
// cert needed). SERVER-GATED and OFF by default: the relay turns it on per device, so only external
// users pay the battery cost and we can dark-launch to a single device before any customer sees it.
// Limits are honest: dies on force-quit / reboot / a long phone call stealing the audio session; the
// interruption observer restarts it when it can. Our-team users keep the real APNs path untouched.
static NSString *const kPendingURL = @"https://www.ruappstore.com/api/v1/mx-relay/pending";
static AVAudioEngine *gKAEngine;        // silent-audio keepalive engine (holds the app alive)
static NSMutableSet *gSeenNotifIds;     // dedup posted local notifications
static dispatch_source_t gPollTimer;

static BOOL AppIsForeground(void) {
    @try {
        Class ua = NSClassFromString(@"UIApplication"); if (!ua) return NO;
        id app = ((id (*)(id, SEL))objc_msgSend)((id)ua, sel_registerName("sharedApplication"));
        if (!app) return NO;
        long st = ((long (*)(id, SEL))objc_msgSend)(app, sel_registerName("applicationState")); // 0=active
        return st == 0;
    } @catch (__unused id e) { return NO; }
}

// Start a looping silent buffer under .playback + .mixWithOthers: iOS keeps the process alive while
// "audio plays", the Ring/Silent switch is ignored, and the user's own music is NOT interrupted.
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
        if (![eng startAndReturnError:nil]) { RLog(@"keepalive: engine start failed"); return; }
        [node scheduleBuffer:buf atTime:nil options:AVAudioPlayerNodeBufferLoops completionHandler:nil];
        [node play];
        gKAEngine = eng;
        RLog(@"keepalive: silent audio started");
    } @catch (__unused id e) {}
}

// Re-activate the session + engine after an interruption ends (e.g. a phone call hung up). On recent
// iOS this can fail while backgrounded; the app-active observer re-runs it when MAX next comes forward.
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

// Raise one local banner on the REAL signed bundle's center (UN classes via runtime, as elsewhere here,
// so we link no extra framework). Deduped by server id; suppressed in the foreground (MAX shows it
// itself). category + "mc" are carried so MAX's own reply handler (h_onresp) fires on the Reply action.
static void PostLocal(NSDictionary *n) {
    @try {
        if (AppIsForeground()) return;
        NSString *nid = n[@"id"] ? [n[@"id"] description] : [[NSUUID UUID] UUIDString];
        if (!gSeenNotifIds) gSeenNotifIds = [NSMutableSet set];
        if ([gSeenNotifIds containsObject:nid]) return;
        [gSeenNotifIds addObject:nid];
        Class cContent = NSClassFromString(@"UNMutableNotificationContent");
        Class cReq = NSClassFromString(@"UNNotificationRequest");
        if (!cContent || !cReq) return;
        id content = ((id (*)(id, SEL))objc_msgSend)(((id (*)(id, SEL))objc_msgSend)((id)cContent, sel_registerName("alloc")), sel_registerName("init"));
        ((void (*)(id, SEL, id))objc_msgSend)(content, sel_registerName("setTitle:"), n[@"title"] ?: @"MAX");
        ((void (*)(id, SEL, id))objc_msgSend)(content, sel_registerName("setBody:"), n[@"body"] ?: @"");
        Class cSound = NSClassFromString(@"UNNotificationSound");
        id snd = cSound ? ((id (*)(id, SEL))objc_msgSend)((id)cSound, sel_registerName("defaultSound")) : nil;
        if (snd) ((void (*)(id, SEL, id))objc_msgSend)(content, sel_registerName("setSound:"), snd);
        if (n[@"category"]) ((void (*)(id, SEL, id))objc_msgSend)(content, sel_registerName("setCategoryIdentifier:"), n[@"category"]);
        if (n[@"mc"]) ((void (*)(id, SEL, id))objc_msgSend)(content, sel_registerName("setUserInfo:"), @{@"mc": n[@"mc"]});
        id req = ((id (*)(id, SEL, id, id, id))objc_msgSend)((id)cReq,
            sel_registerName("requestWithIdentifier:content:trigger:"), nid, content, (id)nil);
        id center = RealScopedCenter();
        if (center && req) ((void (*)(id, SEL, id, id))objc_msgSend)(center,
            sel_registerName("addNotificationRequest:withCompletionHandler:"), req, (id)nil);
    } @catch (__unused id e) {}
}

// Poll the relay for messages the mirror detected but could not push (external user). The relay returns
// {"notifications":[{id,title,body,mc,category}, ...]} and drops them from the queue once served.
static void PollPending(void) {
    @try {
        if (!gKeepAlive || !gClient) return;
        NSString *token = LoginToken(gClient);
        if (!token) return;
        NSMutableDictionary *body = [NSMutableDictionary dictionary];
        body[@"loginToken"] = token;
        NSString *udid = ReadProvisionedUDID();
        if (udid) body[@"udid"] = udid;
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
                // The silent-audio keepalive holds a .playback session, which routes the banner's sound to
                // MEDIA volume (often inaudible) instead of the RINGER. Briefly yield the session so the
                // notification sound plays normally, held alive by a background task so the app is not
                // suspended during the ~1 s gap, then restore the keepalive.
                Class ua = NSClassFromString(@"UIApplication");
                id uapp = ua ? ((id (*)(id, SEL))objc_msgSend)((id)ua, sel_registerName("sharedApplication")) : nil;
                unsigned long bgt = uapp ? ((unsigned long (*)(id, SEL, id))objc_msgSend)(uapp,
                    sel_registerName("beginBackgroundTaskWithExpirationHandler:"), (id)^{}) : 0;
                @try { [[AVAudioSession sharedInstance] setActive:NO
                            withOptions:AVAudioSessionSetActiveOptionNotifyOthersOnDeactivation error:nil]; } @catch (__unused id e3) {}
                for (id it in items) if ([it isKindOfClass:NSDictionary.class]) PostLocal(it);
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    KeepAliveEnsure();   // re-arm the silent-audio keepalive after the sound has played
                    if (uapp && bgt) ((void (*)(id, SEL, unsigned long))objc_msgSend)(uapp, sel_registerName("endBackgroundTask:"), bgt);
                });
            } @catch (__unused id e2) {}
        }] resume];
    } @catch (__unused id e) {}
}

// Turn the whole thing on once (idempotent). Called when a register response enables keepAlive.
static void StartKeepAliveAndPoll(void) {
    @try {
        if (!gKeepAlive || gPollTimer) return;
        KeepAliveStart();
        RLog([NSString stringWithFormat:@"keepalive: signed bundle = %@", ReadRealBundleId() ?: @"(nil)"]);
        // Request notification permission scoped to the REAL (external) bundle so iOS shows the prompt and
        // creates the Settings → Notifications record; the keepAlive path must not rely on
        // ForceRemoteRegistration's dispatch_once (which may not have run, or scoped to the wrong bundle).
        @try {
            id center = RealScopedCenter();
            if (center) {
                void (^authCb)(BOOL, id) = ^(BOOL granted, id err) {
                    RLog([NSString stringWithFormat:@"keepalive auth granted=%d err=%@", granted, err]); };
                ((void (*)(id, SEL, unsigned long, id))objc_msgSend)(center,
                    sel_registerName("requestAuthorizationWithOptions:completionHandler:"), 7UL /* alert|badge|sound */, authCb);
            }
        } @catch (__unused id e) {}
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
        RLog(@"keepalive+poll started");
    } @catch (__unused id e) {}
}

__attribute__((constructor))
static void MAXRelayInit(void) {
    gQueue = dispatch_queue_create("mxrelay", DISPATCH_QUEUE_SERIAL);
    Swizzle("OKMPushServiceRegister", "application:didRegisterForRemoteNotificationsWithDeviceToken:", (IMP)h_apns, &o_apns);
    Swizzle("OKMAppMessengerClient", "setVoIPPushToken:", (IMP)h_voip, &o_voip);
    Swizzle("OKMMessengerClient", "_processLoginResponse:", (IMP)h_loginResp, &o_loginResp);
    Swizzle("OKMPushServiceRegister", "userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:", (IMP)h_onresp, &o_onresp);
    // Call-audio route trace (diagnostic; passes through).
    Swizzle("OKMAudioSession", "setCallActiveWithPlayer:enableSpeaker:completion:", (IMP)h_callActive, &o_callActive);
    Swizzle("OKMAudioSession", "_setActiveWithCategory:player:enableSpeaker:completion:", (IMP)h_setActiveCat, &o_setActiveCat);
    Swizzle("OKMAudioSession", "_setDefaultAudioRouteToSpeaker:completion:", (IMP)h_routeSpk, &o_routeSpk);
    Swizzle("OKMAudioSession", "setShouldOverrideToEarForVoicePlayback:", (IMP)h_ovrEar, &o_ovrEar);
    Swizzle("AVAudioSession", "overrideOutputAudioPort:error:", (IMP)h_avOverride, &o_avOverride);
    Swizzle("AVAudioSession", "setCategory:mode:options:error:", (IMP)h_avCat, &o_avCat);
    // Make incoming calls audible when MAX was closed (restores the 2026-10-21 fix).
    InstallCallAudioObserver();
    Swizzle("CXProvider", "reportNewIncomingCallWithUUID:update:completion:", (IMP)h_reportIncoming, &o_reportIncoming);
    // Silence the false "Enable Notifications" banner + "!" badges (bundle spoof hides real auth).
    // Root fix: answer notification-settings queries from the real-bundle center (authorized).
    Swizzle("UNUserNotificationCenter", "getNotificationSettingsWithCompletionHandler:", (IMP)h_getSettings, &o_getSettings);
    // Belt-and-suspenders: the getters some views read directly (correct return types; a wrong type crashes).
    Swizzle("_TtC16OMPushPermission27PushPermissionBannerService", "isPushEnabled", (IMP)h_isPushEnabled, &o_isPushEnabled);
    Swizzle("OMNotificationsSettings", "areNotificationsEnabled", (IMP)h_notifsEnabled, &o_notifsEnabled);
    // Unlock features hidden by client-side gates (attach "+" sheet, polls). Applied here AND again on
    // app-active: in the full re-signed build the chat-UI class (OKMOneChatRouter) can be registered
    // lazily (after this constructor runs with other injected dylibs), so a one-shot swizzle here may
    // no-op; re-applying once the UI is up guarantees the gate actually hooks. (isWebAppEnabled is left
    // alone — its button appears but the web-app UI never loads in this build.)
    ForceFeatureGates();
    struct rebinding rb = {"nw_connection_send", (void *)my_nw_connection_send, (void **)&orig_nw_connection_send};
    rebind_symbols(&rb, 1);

    // Mute state only reaches the relay at registration. The user mutes/unmutes a chat while the
    // app is open and then leaves it, so re-register when the app backgrounds (and on return): the
    // latest chats_config is read and shipped, so a just-muted chat stops pushing. (UIKit name used
    // as a string to avoid linking UIKit.)
    for (NSString *name in @[@"UIApplicationDidEnterBackgroundNotification", @"UIApplicationDidBecomeActiveNotification"]) {
        BOOL active = [name isEqualToString:@"UIApplicationDidBecomeActiveNotification"];
        [[NSNotificationCenter defaultCenter] addObserverForName:name object:nil queue:nil usingBlock:^(__unused NSNotification *n) {
            if (gClient) Register(gClient, active);
            if (active) {
                ForceFeatureGates();       // re-assert the attach/poll gate once the chat UI is loaded
                ClearDeliveredAndBadge();  // opening MAX clears our relay banners + badge
                if (gKeepAlive) KeepAliveEnsure();  // recover the silent-audio keepalive (a call may have stolen it)
                // Force a real-bundle remote-notification registration once the UI is up, so iOS issues
                // an alert token for com.ruappstore... despite the ru.oneme.app bundle spoof.
                static dispatch_once_t once; dispatch_once(&once, ^{ ForceRemoteRegistration(); RegisterReplyCategories(); });
            }
        }];
    }
}

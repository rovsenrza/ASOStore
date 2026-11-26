// AEAntibot.dylib — stops AliExpress RU's Alibaba Baxia antibot from "punishing" a re-signed
// install with an endless reCAPTCHA / slide-captcha.
//
// Root cause (strings in AliexpressRuBuyer): the antibot (WbAntibotPunishmentGate / BaxiaValidator)
// consumes `AntiBotSDK.SecuritySignals.AppAttestStateProvider` — i.e. a DeviceCheck App Attest
// assertion — as a trust signal. A re-signed (non-App-Store) app cannot produce a valid App Attest
// assertion (Apple binds it to the App Store app identity, not our signing id), so the signal comes
// back FAILED and Baxia scores the device as a bot -> it "punishes" every risk-gated step with a
// captcha, which loops (retryOnInvalidAppCredential).
//
// Fix: make DCAppAttestService report App Attest UNSUPPORTED — exactly as on an older device that
// has no App Attest hardware. The antibot then takes the normal "App Attest not available" path and
// never emits a FAILED attestation, so Baxia stops punishing. Reporting *unsupported* is safer than
// faking success: a forged assertion would be rejected server-side (Apple validates it) and punished
// anyway, whereas "unsupported" is a legitimate, un-suspicious state the SDK already handles.
//
// In-process ObjC swizzle only (no Frida), weak; a load failure never stops the app launching.
#import <Foundation/Foundation.h>
#import <objc/runtime.h>

static BOOL ae_isSupported_NO(id self, SEL _cmd) { return NO; }

static void ae_forceUnsupported(const char *clsName) {
    Class c = NSClassFromString([NSString stringWithUTF8String:clsName]);
    if (!c) return;
    SEL sel = @selector(isSupported);
    Method m = class_getInstanceMethod(c, sel);
    if (m) {
        method_setImplementation(m, (IMP)ae_isSupported_NO);
    } else {
        // isSupported not present as an instance method: add it so the getter returns NO.
        class_addMethod(c, sel, (IMP)ae_isSupported_NO, "c@:");
    }
}

__attribute__((constructor)) static void AEAntibotInit(void) {
    @autoreleasepool {
        // DeviceCheck App Attest service used by both the antibot's AppAttestStateProvider and
        // Firebase/Google App Check (GACAppAttestProvider), which all gate on isSupported first.
        ae_forceUnsupported("DCAppAttestService");
    }
}

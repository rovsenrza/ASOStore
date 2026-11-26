# Builds AEAntibot.dylib: makes DCAppAttestService report App Attest unsupported so AliExpress RU's
# Baxia antibot stops looping a captcha on a re-signed install. Generic (no per-app variant);
# injected for the bundle ids in storefront.signing.ae_antibot.bundle_ids.
SDK   := iphoneos
CLANG := xcrun --sdk $(SDK) clang
CFLAGS := -arch arm64 -arch arm64e -miphoneos-version-min=14.0 -fobjc-arc -O2 -fvisibility=hidden -Wall \
	  -dynamiclib -install_name @rpath/AEAntibot.dylib -framework Foundation

all: AEAntibot.dylib

AEAntibot.dylib: AEAntibot.m
	$(CLANG) $(CFLAGS) -o $@ AEAntibot.m
	@codesign --remove-signature $@ 2>/dev/null || true
	@echo "built $@ ($$(lipo -archs $@))"

clean:
	rm -f AEAntibot.dylib

.PHONY: all clean

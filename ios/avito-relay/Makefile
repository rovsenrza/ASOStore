# Builds AvitoRelay.dylib, injected into re-signed Avito (listing 67) by the signing pipeline
# (storefront.signing.relay_hook). Notifications-only capture hook for the Avito push mirror.
# Run on macOS with Xcode.
SDK   := iphoneos
CLANG := xcrun --sdk $(SDK) clang
OUT   := AvitoRelay.dylib
FRAMEWORKS := -framework Foundation -framework UIKit -framework Security -framework UserNotifications -framework AVFoundation
CFLAGS := -arch arm64 -arch arm64e -miphoneos-version-min=13.0 -fobjc-arc -O2 -fvisibility=hidden -Wall

$(OUT): AvitoRelay.m
	$(CLANG) $(CFLAGS) -dynamiclib -install_name @executable_path/$(OUT) $(FRAMEWORKS) -o $@ AvitoRelay.m
	@codesign --remove-signature $@ 2>/dev/null || true
	@lipo -archs $@

clean:
	rm -f $(OUT)

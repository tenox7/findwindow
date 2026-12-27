-include .env

NAME = FindWindow
APP = $(NAME).app
DMG = $(NAME).dmg
SRC = App.swift Windows.swift
BUILD = build
# No DEV_ID: sign for this Mac only. macOS then asks for the Accessibility permission after each build.
CODESIGN = codesign --force $(if $(DEV_ID),--timestamp --sign "$(DEV_ID)",--sign -)

app: $(APP)

$(BUILD)/%: $(SRC)
	@mkdir -p $(BUILD)
	swiftc -O -target $*-apple-macos14.0 -module-name $(NAME) -F/System/Library/PrivateFrameworks -framework SkyLight $(SRC) -o $@

$(APP): $(BUILD)/arm64 $(BUILD)/x86_64 Info.plist AppIcon.icns Makefile
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS $(APP)/Contents/Resources
	cp Info.plist $(APP)/Contents/
	cp AppIcon.icns $(APP)/Contents/Resources/
	lipo -create $(BUILD)/arm64 $(BUILD)/x86_64 -output $(APP)/Contents/MacOS/$(NAME)
	$(CODESIGN) --options runtime $(APP)

install: $(APP)
	-pkill -x $(NAME)
	rm -rf /Applications/$(APP)
	cp -R $(APP) /Applications/
	open /Applications/$(APP)

dmg: $(APP)
	rm -rf $(BUILD)/dmg $(DMG)
	mkdir -p $(BUILD)/dmg
	cp -R $(APP) $(BUILD)/dmg/
	ln -s /Applications $(BUILD)/dmg/Applications
	hdiutil create -volname $(NAME) -srcfolder $(BUILD)/dmg -ov -format UDZO $(DMG)

release: dmg
	@test -n "$(DEV_ID)" -a -n "$(NOTARY_PROFILE)" || { echo "Copy .env.example to .env and fill it in"; exit 1; }
	$(CODESIGN) $(DMG)
	xcrun notarytool submit $(DMG) --keychain-profile "$(NOTARY_PROFILE)" --wait
	xcrun stapler staple $(DMG)

clean:
	rm -rf $(APP) $(DMG) $(BUILD)

.PHONY: app install dmg release clean
.SECONDARY:

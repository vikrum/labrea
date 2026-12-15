APP       := build/labrea.app
APPDIR    ?= $(HOME)/Applications
BINDIR    ?= $(HOME)/.local/bin
# Code-signing identity. "-" is ad-hoc. Ad-hoc signatures change on every rebuild,
# so after a rebuild the keychain asks once per key ("Always Allow" fixes it).
# Set SIGN_ID to a stable identity (e.g. "Apple Development: ...") to avoid that.
# --options runtime enables the hardened runtime: it blocks DYLD_INSERT_LIBRARIES
# and other ways of loading foreign code into labrea, which could otherwise read
# its keychain items without Touch ID.
SIGN_ID   ?= -

.PHONY: all build app install uninstall run clean

all: app

build:
	swift build -c release

app: build
	rm -rf $(APP)
	mkdir -p $(APP)/Contents/MacOS
	cp Resources/Info.plist $(APP)/Contents/Info.plist
	cp "$$(swift build -c release --show-bin-path)/labrea" $(APP)/Contents/MacOS/labrea
	codesign --force --options runtime --sign "$(SIGN_ID)" --identifier dev.labrea.app $(APP)
	@echo "built $(APP)"

install: app
	mkdir -p "$(APPDIR)" "$(BINDIR)"
	-pkill -x labrea
	rm -rf "$(APPDIR)/labrea.app"
	cp -R $(APP) "$(APPDIR)/labrea.app"
	ln -sf "$(APPDIR)/labrea.app/Contents/MacOS/labrea" "$(BINDIR)/labrea"
	open "$(APPDIR)/labrea.app"
	@echo "installed $(APPDIR)/labrea.app and $(BINDIR)/labrea"

uninstall:
	-pkill -x labrea
	rm -rf "$(APPDIR)/labrea.app" "$(BINDIR)/labrea"
	@echo "keychain items (service 'labrea') and ~/Library/Application Support/labrea were left in place"

run: app
	open $(APP)

clean:
	rm -rf .build build

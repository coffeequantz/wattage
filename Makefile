APP    := build/Wattage.app
CFLAGS := -O2 -Wall -Wextra -Wno-unused-parameter -Wno-four-char-constants -Wno-unused-function -mmacosx-version-min=14.0

.PHONY: all install uninstall clean
all: build/wattmeter $(APP)

build/wattmeter: src/wattmeter.c src/smc.h
	mkdir -p build
	clang $(CFLAGS) src/wattmeter.c -framework IOKit -framework CoreFoundation -o $@

$(APP): src/main.m src/smc.h Info.plist
	mkdir -p "$(APP)/Contents/MacOS"
	cp Info.plist "$(APP)/Contents/Info.plist"
	clang $(CFLAGS) -fobjc-arc src/main.m -framework Cocoa -framework IOKit -framework ServiceManagement -o "$(APP)/Contents/MacOS/Wattage"
	codesign -f -s - -o runtime "$(APP)"
	touch "$(APP)"

install: all
	rm -rf /Applications/Wattage.app
	ditto "$(APP)" /Applications/Wattage.app
	open /Applications/Wattage.app

# Quit the app first. Leaves the graphics mode as it is.
uninstall:
	rm -rf /Applications/Wattage.app
	sudo rm -f /etc/sudoers.d/wattage

clean:
	rm -rf build

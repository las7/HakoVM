BIN := .build/release/hako

.PHONY: build sign test bench install clean
build:
	swift build -c release --product hako
	$(MAKE) sign

sign:
	codesign --force --sign - --timestamp=none --entitlements=signing/vz.entitlements $(BIN)

test:
	swift test

clean:
	rm -rf .build

bench: build
	.build/release/hako bench --execs 20

install: build
	mkdir -p $(HOME)/.local/bin
	install -m 755 $(BIN) $(HOME)/.local/bin/hako
	codesign --force --sign - --timestamp=none --entitlements=signing/vz.entitlements $(HOME)/.local/bin/hako
	@echo "installed to $(HOME)/.local/bin/hako"

BIN := .build/release/mvm

.PHONY: build sign run clean
build:
	swift build -c release --product mvm
	$(MAKE) sign

sign:
	codesign --force --sign - --timestamp=none --entitlements=signing/vz.entitlements $(BIN)

clean:
	rm -rf .build

bench: build
	.build/release/mvm bench --execs 20

install: build
	mkdir -p $(HOME)/.local/bin
	install -m 755 $(BIN) $(HOME)/.local/bin/mvm
	codesign --force --sign - --timestamp=none --entitlements=signing/vz.entitlements $(HOME)/.local/bin/mvm
	@echo "installed to $(HOME)/.local/bin/mvm"

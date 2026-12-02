BIN := .build/release/hako

.PHONY: build sign test redteam bench install clean
build:
	swift build -c release --product hako
	$(MAKE) sign

sign:
	codesign --force --sign - --timestamp=none --entitlements=signing/vz.entitlements $(BIN)

test:
	swift test
	python3 hooks/test_hook.py

# Needs a Mac that can boot VMs and a `py-deps` commit; see the script header.
redteam: build
	HAKO_BIN=$(CURDIR)/$(BIN) scripts/redteam.sh

clean:
	rm -rf .build

bench: build
	.build/release/hako bench --execs 20

install: build
	mkdir -p $(HOME)/.local/bin
	install -m 755 $(BIN) $(HOME)/.local/bin/hako
	codesign --force --sign - --timestamp=none --entitlements=signing/vz.entitlements $(HOME)/.local/bin/hako
	@echo "installed to $(HOME)/.local/bin/hako"

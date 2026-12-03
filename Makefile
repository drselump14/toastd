BIN    := .build/release/toast
LABEL  := com.dr_selump14.toastd
PLIST  := $(HOME)/Library/LaunchAgents/$(LABEL).plist

$(BIN): Package.swift Sources/toast/*.swift
	swift build -c release

# /usr/local/bin: Karabiner shell commands only get a minimal PATH
install: $(BIN)
	ln -sf $(CURDIR)/$(BIN) $(HOME)/.local/bin/toast
	ln -sf $(CURDIR)/$(BIN) /usr/local/bin/toast
	mkdir -p $(HOME)/.config/toastd
	test -e $(HOME)/.config/toastd/config.yaml || cp config.example.yaml $(HOME)/.config/toastd/config.yaml
	sed -e 's|@BIN@|$(CURDIR)/$(BIN)|' -e 's|@HOME@|$(HOME)|' $(LABEL).plist.in > $(PLIST)
	launchctl bootout gui/$$(id -u)/$(LABEL) 2>/dev/null || true
	launchctl bootstrap gui/$$(id -u) $(PLIST) || { sleep 1; launchctl bootstrap gui/$$(id -u) $(PLIST); }

restart: $(BIN)
	launchctl kickstart -k gui/$$(id -u)/$(LABEL)

uninstall:
	launchctl bootout gui/$$(id -u)/$(LABEL) 2>/dev/null || true
	rm -f $(PLIST) $(HOME)/.local/bin/toast /usr/local/bin/toast

.PHONY: install restart uninstall

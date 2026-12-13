# The bundle to build and run. Override it to leave a running copy alone: make test APP=build/dev/Niu.app
APP ?= build/Niu.app
export APP

all: app

app:
	./build-app.sh

run: app
	open "$(APP)"

screenshot: app
	"$(APP)/Contents/MacOS/Niu" --screenshot build/shots/now.png

# Extra arguments for the test run, e.g. RUNARGS="-ApplePersistenceIgnoreState YES" (argument domain only).
RUNARGS ?=

test: app strings test-appcast
	"$(APP)/Contents/MacOS/Niu" --selftest $(RUNARGS)

# The release workflow's appcast script against sample zips, with Sparkle's sign_update (resolved by the app build)
# and throwaway keys in a temporary folder (MECHANICS.md, "Updates"). No network.
test-appcast: app
	/usr/bin/python3 -I tools/test-appcast.py

# Every interface string used in the code has its Spanish and Catalan translation.
strings:
	python3 tools/check-strings.py
	python3 tools/check-chrome.py

.PHONY: all app run screenshot test strings test-appcast

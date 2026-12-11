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

test: app strings
	"$(APP)/Contents/MacOS/Niu" --selftest $(RUNARGS)

# Every interface string used in the code has its Spanish and Catalan translation.
strings:
	python3 tools/check-strings.py
	python3 tools/check-chrome.py

.PHONY: all app run screenshot test strings

# Builds the native modules (hyprspoon.native.*) against Hammerspoon's own Lua
# headers; Lua's symbols are resolved from Hammerspoon when they load.
# A reload picks up a rebuilt module.
#
# Override the paths if Hammerspoon lives elsewhere, e.g.
#   make HS_APP=~/Applications/Hammerspoon.app

HS_APP ?= /Applications/Hammerspoon.app
HS_HEADERS ?= $(HS_APP)/Contents/Frameworks/LuaSkin.framework/Headers
# e.g. EXTRA="-fsanitize=address" (tests/run.sh).
EXTRA ?=
CFLAGS = -std=c11 -O2 -Wall -Wextra -arch arm64 -arch x86_64 -I$(HS_HEADERS) $(EXTRA)
LDFLAGS = -bundle -undefined dynamic_lookup -framework CoreFoundation -framework CoreGraphics \
	-framework ApplicationServices -framework Carbon

MODULES = border.so events.so hover.so frames.so slide.so observer.so standin.so

all: $(MODULES)

# Objective-C for CoreAnimation, its objects retained by hand (no ARC).
# Build to a temporary file and atomically rename so rebuilding while
# Hammerspoon has the bundle mmap'd can never cause SIGBUS.
border.so: border.m skylight.h preview.h luacall.h
	clang $(CFLAGS) $(LDFLAGS) -framework Foundation -framework QuartzCore -framework CoreText border.m -o $@.tmp && mv -f $@.tmp $@
slide.so: slide.m overview.m slide_internal.h skylight.h lift.h luacall.h
	clang $(CFLAGS) $(LDFLAGS) -framework Foundation -framework QuartzCore -framework CoreText -framework CoreImage -framework ImageIO slide.m overview.m -o $@.tmp && mv -f $@.tmp $@
observer.so: observer.m luacall.h
	clang $(CFLAGS) $(LDFLAGS) -framework Foundation -framework AppKit observer.m -o $@.tmp && mv -f $@.tmp $@
standin.so: standin.m skylight.h luacall.h
	clang $(CFLAGS) -DHS_BUILD=$(shell date +%s) $(LDFLAGS) -framework Foundation -framework AppKit -framework QuartzCore -framework CoreText standin.m -o $@.tmp && mv -f $@.tmp $@
events.so: events.c skylight.h luacall.h
hover.so: hover.c luacall.h
frames.so: frames.c drag.c focus.c tabs.c frames.h lift.h luacall.h preview.h skylight.h

%.so:
	clang $(CFLAGS) $(LDFLAGS) $(filter %.c,$^) -o $@.tmp && mv -f $@.tmp $@

clean:
	rm -f $(MODULES)

.PHONY: all clean

#!/bin/sh
# Runs the unit tests with plain Lua; no Hammerspoon needed.
# (tests/performance.lua is a live benchmark, run inside Hammerspoon.)
set -e
cd "$(dirname "$0")/.."

# A name that's neither ours nor Lua's is a local used before it's declared,
# or a missing require: nil at run time, on whichever path gets there first.
known='_G assert collectgarbage debug error getmetatable hs io ipairs load loadfile math next os package pairs pcall print rawequal rawget rawlen rawset require select setmetatable spoon string table tonumber tostring type utf8 xpcall'
stray=0
for f in init.lua hyprspoon/*.lua; do
	for name in $(luac -l -l -p "$f" | sed -n 's/.*TABUP.*_ENV "\([^"]*\)".*/\1/p' | sort -u); do
		case " $known " in
		*" $name "*) ;;
		*) echo "$f: undeclared global '$name'" >&2; stray=1 ;;
		esac
	done
done
[ "$stray" = 0 ] || exit 1
echo "ok no undeclared globals"

for t in tests/*_test.lua; do
	lua "$t"
	echo "ok $t"
done

# More of the simulator's sequences: SIM_SEEDS=200 tests/run.sh
i=1
while [ "$i" -le "${SIM_SEEDS:-10}" ]; do
	SIM_SEED=$i lua tests/e2e_simulator_test.lua >/dev/null || { echo "simulator failed: SIM_SEED=$i" >&2; exit 1; }
	i=$((i + 1))
done
echo "ok simulator, ${SIM_SEEDS:-10} more sequences"

# SANITIZE=address,undefined (or thread) checks the native tests for memory
# errors (or races) too.
san=${SANITIZE:+-g -fsanitize=$SANITIZE}

# Native query logic uses mocked AX and WindowServer calls, never real apps.
if [ "$(uname -s)" = Darwin ] && command -v pkg-config >/dev/null 2>&1 && pkg-config --exists lua; then
    native_tmp=$(mktemp -d /tmp/hyprspoon-native-tests.XXXXXX)
    trap 'rm -rf "$native_tmp"' EXIT HUP INT TERM
    clang -std=c11 -O2 -Wall -Wextra $san $(pkg-config --cflags lua) \
        tests/native_tabs_probe_test.c $(pkg-config --libs lua) \
        -framework ApplicationServices -framework CoreGraphics -framework CoreFoundation \
        -o "$native_tmp/native_tabs_test"
    "$native_tmp/native_tabs_test"
    echo "ok tests/native_tabs_probe_test.c"
    clang -std=c11 -O2 -Wall -Wextra $san $(pkg-config --cflags lua) \
        tests/native_events_test.c $(pkg-config --libs lua) \
        -framework CoreGraphics -framework CoreFoundation \
        -o "$native_tmp/native_events_test"
    "$native_tmp/native_events_test"
    echo "ok tests/native_events_test.c"
    clang -std=c11 -O2 -Wall -Wextra $san $(pkg-config --cflags lua) \
        tests/native_frames_drag_test.c $(pkg-config --libs lua) \
        -framework ApplicationServices -framework CoreGraphics -framework CoreFoundation \
        -o "$native_tmp/native_frames_drag_test"
    "$native_tmp/native_frames_drag_test"
    echo "ok tests/native_frames_drag_test.c"
    clang -std=c11 -O2 -Wall -Wextra $san $(pkg-config --cflags lua) \
        tests/native_frames_test.c $(pkg-config --libs lua) \
        -framework ApplicationServices -framework CoreGraphics -framework CoreFoundation \
        -o "$native_tmp/native_frames_test"
    "$native_tmp/native_frames_test"
    echo "ok tests/native_frames_test.c"

    # The real modules, opened and closed as reloads do. Built here against
    # this Lua's headers, not Hammerspoon's.
    cp -R hyprspoon/native "$native_tmp/native"
    find "$native_tmp/native" -name '*.so' -delete
    make -s -C "$native_tmp/native" HS_HEADERS="$(pkg-config --variable=includedir lua)" EXTRA="$san"
    clang -Wall -Wextra $san $(pkg-config --cflags lua) \
        tests/native_lifecycle_test.m $(pkg-config --libs lua) \
        -framework AppKit -framework Foundation -Wl,-export_dynamic \
        -o "$native_tmp/native_lifecycle_test"
    "$native_tmp/native_lifecycle_test" "$native_tmp/native"
    echo "ok tests/native_lifecycle_test.m"
fi

// Opens, uses and closes every native module over and over, as reloading
// Hammerspoon does, with the main run loop turning in between so anything a
// module left behind gets to run. Moves no windows and shows nothing.
// Usage: native_lifecycle_test <directory holding the built modules>
#import <AppKit/AppKit.h>
#include <assert.h>
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

#include "lauxlib.h"
#include "lua.h"
#include "lualib.h"

static const struct { const char *name, *use; } modules[] = {
    { "events", "m.start(function() end) m.created(function() end) m.watch({}) m.filter(true)" },
    { "hover", "m.start(function() end) m.invalidate() m.topAt(10, 10)" },
    { "frames", "m.liveIDs() m.bounds({ 1 }) m.constraints({ 1 }) m.stacking() m.tabSnapshot(function() end)" },
    { "border", "m.watch({}) m.mask(true) m.remask() m.focus(nil, 0, 0)" },
    { "slide", "m.onChange(function() end) m.onReady(function() end) m.forgetWindow(1)" },
    { "observer", "m.start(function() end, {}) m.list()" },
    // A panel is made, but stays see-through: never shown.
    { "standin", "m.start({ onTouch = function() end, onPress = function() end })"
                 " m.ensure({ id = 1, x = 0, y = 0, w = 80, h = 60, app = 'test', title = 'test' })"
                 " m.setStream(1, true) m.setZones({ { tileID = 2, x = 0, y = 0, w = 9, h = 9,"
                 " panels = { { wid = 1, panel = 1 } } } }, { 1 }) m.hide(1)" },
};
#define COUNT (sizeof(modules) / sizeof(modules[0]))

static void turn(double seconds) {
    @autoreleasepool {
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, seconds, false);
    }
}

// One Lua state's life. `stop` calls each module's stop() first, as the
// Spoon does; without it only the finalizers clean up.
static void run(const char *dir, bool stop, double wait) {
    @autoreleasepool {
        lua_State *L = luaL_newstate();
        luaL_openlibs(L);
        for (size_t i = 0; i < COUNT; i++) {
            char code[2048];
            snprintf(code, sizeof(code),
                "local open = assert(package.loadlib('%s/%s.so', 'luaopen_hyprspoon_native_%s'))\n"
                "local m = open() %s\n"
                "if %s and m.stop then m.stop() end _G['%s'] = m",
                dir, modules[i].name, modules[i].name, modules[i].use, stop ? "true" : "false", modules[i].name);
            if (luaL_dostring(L, code) != LUA_OK) {
                fprintf(stderr, "%s: %s\n", modules[i].name, lua_tostring(L, -1));
                exit(1);
            }
        }
        if (wait > 0) turn(wait);
        lua_close(L);
    }
}

int main(int argc, char **argv) {
    assert(argc == 2);
    [NSApplication sharedApplication];
    for (int i = 0; i < 12; i++) {
        run(argv[1], i % 2, i % 3 * 0.03);
        turn(i % 4 * 0.02);
    }
    turn(0.6); // timers, retries and late releases
    for (size_t i = 0; i < COUNT; i++) {
        char path[1024];
        snprintf(path, sizeof(path), "%s/%s.so", argv[1], modules[i].name);
        if (!dlopen(path, RTLD_NOW | RTLD_NOLOAD)) {
            fprintf(stderr, "%s was unloaded: late callbacks would crash\n", modules[i].name);
            return 1;
        }
    }
    // A rebuilt module is loaded afresh through a link of its own, as
    // hyprspoon/util.lua's buildPath does.
    char path[1024], own[1100], command[8192];
    snprintf(path, sizeof(path), "%s/hover.so", argv[1]);
    void *before = dlsym(dlopen(path, RTLD_NOW), "luaopen_hyprspoon_native_hover");
    snprintf(own, sizeof(own), "%s/hover-rebuilt.so", argv[1]);
    snprintf(command, sizeof(command), "cp '%s' '%s.tmp' && mv -f '%s.tmp' '%s' && ln '%s' '%s'",
        path, path, path, path, path, own);
    assert(system(command) == 0);
    void *after = dlsym(dlopen(own, RTLD_NOW), "luaopen_hyprspoon_native_hover");
    assert(before && after && before != after);
    puts("Native lifecycle tests passed");
    return 0;
}

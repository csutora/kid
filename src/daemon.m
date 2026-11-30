#import "daemon.h"

#import <AppKit/AppKit.h>
#import <ApplicationServices/ApplicationServices.h>
#import <IOKit/hid/IOHIDProperties.h>
#import <IOKit/hidsystem/IOHIDLib.h>
#import <IOKit/hidsystem/IOHIDEventSystemClient.h>
#import <IOKit/hidsystem/IOHIDParameter.h>
#import <IOKit/hidsystem/IOLLEvent.h>
#include <mach/mach_time.h>
#include <signal.h>
#include <spawn.h>

#import "config.h"
#import "ipc.h"
#import "keyboards.h"

extern char **environ;

typedef enum : uint8_t {
    key_passthrough,
    key_held,
    key_layer,
    key_swallowed,
} key_state_t;

static const double flash_interval_ms = 200;

static NSString *config_path;
static bool config_optional;
static kid_config *config;
static kid_keyboards *keyboards;
static NSString *frontmost_app;
static CFMachPortRef tap;
static IOHIDEventSystemClientRef hid_client;

static key_state_t key_states[128];
static CGKeyCode layer_targets[128];

static bool caps_down;
static bool caps_used;
static uint64_t caps_since;
static CGEventRef caps_event;
static CGKeyCode held_keys[hold_max];
static CGEventFlags held_key_flags[hold_max];
static int held_count;
static CGEventFlags held_flags;

static uint64_t elapsed_ms(uint64_t since) {
    static mach_timebase_info_data_t timebase;
    if (!timebase.denom) mach_timebase_info(&timebase);
    return (mach_absolute_time() - since) * timebase.numer / timebase.denom / 1000000;
}

static void remap_caps_lock(void) {
    if (!hid_client) hid_client = IOHIDEventSystemClientCreateSimpleClient(kCFAllocatorDefault);
    NSArray *mapping = @[@{
        @kIOHIDKeyboardModifierMappingSrcKey: @0x700000039,
        @kIOHIDKeyboardModifierMappingDstKey: @0x700000029,
    }];
    if (!IOHIDEventSystemClientSetProperty(hid_client, CFSTR(kIOHIDUserKeyUsageMapKey), (__bridge CFArrayRef)mapping)) {
        fprintf(stderr, "kid: could not remap caps lock to escape\n");
    }
}

static CGEventFlags hold_flags(void) {
    CGEventFlags flags = 0;
    for (int i = 0; i < config->hold_count; i++) flags |= config->hold_key_flags[i];
    return flags;
}

static modifiers_t modifiers_from(CGEventFlags flags) {
    static const struct {
        int mod;
        CGEventFlags generic, left, right;
    } masks[] = {
        {mod_command, kCGEventFlagMaskCommand, NX_DEVICELCMDKEYMASK, NX_DEVICERCMDKEYMASK},
        {mod_option, kCGEventFlagMaskAlternate, NX_DEVICELALTKEYMASK, NX_DEVICERALTKEYMASK},
        {mod_control, kCGEventFlagMaskControl, NX_DEVICELCTLKEYMASK, NX_DEVICERCTLKEYMASK},
        {mod_shift, kCGEventFlagMaskShift, NX_DEVICELSHIFTKEYMASK, NX_DEVICERSHIFTKEYMASK},
    };
    modifiers_t mods = {0};
    for (size_t i = 0; i < sizeof masks / sizeof *masks; i++) {
        mods.left[masks[i].mod] = flags & masks[i].left;
        mods.right[masks[i].mod] = flags & masks[i].right;
        if ((flags & masks[i].generic) && !mods.left[masks[i].mod] && !mods.right[masks[i].mod]) {
            mods.left[masks[i].mod] = true;
        }
    }
    return mods;
}

static void run(NSString *command) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        posix_spawnattr_t attr;
        posix_spawnattr_init(&attr);
        posix_spawnattr_setflags(&attr, POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK |
                                            POSIX_SPAWN_CLOEXEC_DEFAULT);
        sigset_t signals;
        sigemptyset(&signals);
        posix_spawnattr_setsigmask(&attr, &signals);
        sigaddset(&signals, SIGCHLD);
        sigaddset(&signals, SIGPIPE);
        sigaddset(&signals, SIGHUP);
        posix_spawnattr_setsigdefault(&attr, &signals);

        posix_spawn_file_actions_t actions;
        posix_spawn_file_actions_init(&actions);
        posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
        posix_spawn_file_actions_addinherit_np(&actions, STDOUT_FILENO);
        posix_spawn_file_actions_addinherit_np(&actions, STDERR_FILENO);

        pid_t pid;
        char *argv[] = {"/bin/sh", "-c", (char *)command.UTF8String, NULL};
        int result = posix_spawn(&pid, argv[0], &actions, &attr, argv, environ);
        if (result) fprintf(stderr, "kid: could not run `%s`: %s\n", command.UTF8String, strerror(result));

        posix_spawn_file_actions_destroy(&actions);
        posix_spawnattr_destroy(&attr);
    });
}

static kid_binding *find_binding(CGKeyCode code, modifiers_t mods) {
    for (kid_binding *b in config.bindings) {
        if ([b matches_key:code modifiers:mods app:frontmost_app]) return b;
    }
    return nil;
}

static CGEventRef remap(CGEventRef event, CGKeyCode target, bool down, CGEventFlags synthetic) {
    CGEventSourceRef source = CGEventCreateSourceFromEvent(event);
    CGEventRef out = CGEventCreateKeyboardEvent(source, target, down);
    if (source) CFRelease(source);
    if (!out) return event;
    CGEventFlags flags = CGEventGetFlags(event) & ~(kCGEventFlagMaskSecondaryFn | kCGEventFlagMaskNumericPad);
    if (synthetic) flags = (flags & ~synthetic) | ([keyboards held_modifiers] & synthetic);
    CGEventSetFlags(out, flags | key_implicit_flags(target));
    CGEventSetTimestamp(out, CGEventGetTimestamp(event));
    CGEventSetIntegerValueField(out, kCGKeyboardEventAutorepeat,
                                CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat));
    CGEventSetIntegerValueField(out, kCGKeyboardEventKeyboardType,
                                CGEventGetIntegerValueField(event, kCGKeyboardEventKeyboardType));
    return out;
}

// apps that track modifiers through flags changed events (like sdl) ignore the flags on key events, so
// holding caps also presses and releases the modifiers themselves. the system state includes these,
// so the physically held ones are read from the keyboards instead. the pressed keys are remembered so
// a config reload in between still releases them
static void set_held(CGEventTapProxy proxy, bool held) {
    if (held == (held_count > 0)) return;
    if (held) {
        held_count = config->hold_count;
        memcpy(held_keys, config->hold_keys, sizeof held_keys);
        memcpy(held_key_flags, config->hold_key_flags, sizeof held_key_flags);
    }
    CGEventFlags physical = [keyboards held_modifiers] |
                            (CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState) & kCGEventFlagMaskSecondaryFn);
    CGEventFlags synthetic = held ? 0 : held_flags;
    for (int i = 0; i < held_count; i++) {
        int k = held ? i : held_count - 1 - i;
        synthetic = held ? synthetic | held_key_flags[k] : synthetic & ~held_key_flags[k];
        CGEventRef event = CGEventCreateKeyboardEvent(NULL, held_keys[k], held);
        if (!event) continue;
        CGEventSetType(event, kCGEventFlagsChanged);
        CGEventSetFlags(event, physical | synthetic);
        if (proxy) {
            CGEventTapPostEvent(proxy, event);
        } else {
            CGEventPost(kCGHIDEventTap, event);
        }
        CFRelease(event);
    }
    held_flags = synthetic;
    if (!held) held_count = 0;
}

static CGEventRef caps_released(CGEventTapProxy proxy, CGEventRef event) {
    caps_down = false;
    set_held(proxy, false);
    CGEventRef down = caps_event;
    caps_event = NULL;
    bool tapped = !caps_used && elapsed_ms(caps_since) <= config->tap_timeout_ms;
    if (tapped && down) CGEventTapPostEvent(proxy, down);
    if (down) CFRelease(down);
    return tapped ? event : NULL;
}

// a tap without permission stalls every key press system wide until it times out, so kid exits
// instead of ever reenabling it
static void stop(const char *reason) {
    if (tap) CGEventTapEnable(tap, false);
    set_held(NULL, false);
    fprintf(stderr, "kid: %s, exiting. run `kid restart` once it's fixed\n", reason);
    exit(1);
}

static CGEventRef on_event(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *context) {
    if (type == kCGEventTapDisabledByTimeout) stop("the event tap timed out, likely because a permission was revoked");
    if (type == kCGEventTapDisabledByUserInput) {
        CGEventTapEnable(tap, true);
        return event;
    }

    if (type == kCGEventFlagsChanged) {
        if (held_flags) CGEventSetFlags(event, CGEventGetFlags(event) | held_flags);
        return event;
    }
    if (type != kCGEventKeyDown && type != kCGEventKeyUp) return event;
    CGKeyCode code = (CGKeyCode)CGEventGetIntegerValueField(event, kCGKeyboardEventKeycode);
    if (code >= 128) return event;
    bool down = type == kCGEventKeyDown;
    bool repeat = CGEventGetIntegerValueField(event, kCGKeyboardEventAutorepeat);

    if (code == key_escape) {
        if (down && !caps_down && !repeat && [keyboards caps_held]) {
            caps_down = true;
            caps_used = false;
            caps_since = mach_absolute_time();
            caps_event = CGEventCreateCopy(event);
            return NULL;
        }
        if (down && caps_down && repeat && key_states[code] == key_passthrough) return NULL;
        if (!down && caps_down && ![keyboards caps_held]) return caps_released(proxy, event);
    }

    key_state_t state = key_states[code];
    CGEventFlags synthetic = held_flags;
    if (down && !repeat) {
        kid_binding *binding;
        if (caps_down) caps_used = true;
        if (caps_down && config->layer[code] >= 0 && ![config.layer_unless_apps containsObject:frontmost_app]) {
            state = key_layer;
            layer_targets[code] = config->layer[code];
        } else if ((binding = find_binding(code, modifiers_from(CGEventGetFlags(event) | (caps_down ? hold_flags() : 0))))) {
            state = key_swallowed;
            run(binding.command);
        } else {
            state = caps_down ? key_held : key_passthrough;
        }
        key_states[code] = state;
        if (state == key_held) set_held(proxy, true);
        if (state == key_layer) set_held(proxy, false);
    } else if (!down) {
        key_states[code] = key_passthrough;
    }

    switch (state) {
        case key_passthrough:
            return event;
        case key_held:
            CGEventSetFlags(event, CGEventGetFlags(event) | held_flags);
            return event;
        case key_layer:
            return remap(event, layer_targets[code], down, synthetic);
        case key_swallowed:
            return NULL;
    }
    return event;
}

static bool start_tap(void) {
    if (tap) return true;
    CGEventMask mask = CGEventMaskBit(kCGEventKeyDown) | CGEventMaskBit(kCGEventKeyUp) | CGEventMaskBit(kCGEventFlagsChanged);
    tap = CGEventTapCreate(kCGHIDEventTap, kCGHeadInsertEventTap, kCGEventTapOptionDefault, mask, on_event, NULL);
    if (!tap) return false;
    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
    CFRelease(source);
    return true;
}

static void start(void) {
    bool input = [keyboards start] == kIOReturnSuccess;
    if (!input && IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)) input = [keyboards start] == kIOReturnSuccess;
    bool control = AXIsProcessTrusted() && start_tap();
    if (input && control) {
        fprintf(stderr, "kid: running\n");
        return;
    }
    if (!input) fprintf(stderr, "kid: missing the input monitoring permission\n");
    if (!control) {
        fprintf(stderr, "kid: missing the device control and data access (accessibility) permission\n");
        AXIsProcessTrustedWithOptions((__bridge CFDictionaryRef) @{(__bridge NSString *)kAXTrustedCheckOptionPrompt: @YES});
    }
    fprintf(stderr, "kid: grant it in system settings > privacy & security, then run `kid restart`\n");
    exit(1);
}

static NSString *led_status(void) {
    static NSString *const names[] = {[led_auto] = @"auto", [led_on] = @"on", [led_off] = @"off"};
    return [NSString stringWithFormat:@"{\"override\":\"%@\",\"state\":\"%@\"}", names[keyboards.led_override],
                                      keyboards.led_state ? @"on" : @"off"];
}

static NSString *handle(NSString *request) {
    NSArray<NSString *> *words = [request componentsSeparatedByString:@" "];
    if (words.count == 4 && [words[0] isEqualToString:@"led"] && [words[1] isEqualToString:@"flash"]) {
        int times = words[2].intValue;
        double speed = words[3].doubleValue;
        if (times < 1 || times > 100 || !(speed > 0) || speed > 100) {
            return @"{\"error\":\"expected 1 to 100 flashes and a speed above 0 and up to 100\"}";
        }
        [keyboards flash:times interval_ms:flash_interval_ms / speed];
        return led_status();
    }
    if (![words.firstObject isEqualToString:@"led"] || words.count > 2) {
        return @"{\"error\":\"unknown request\"}";
    }
    if (words.count == 2) {
        NSDictionary *overrides = @{@"auto": @(led_auto), @"on": @(led_on), @"off": @(led_off)};
        NSNumber *value = overrides[words[1]];
        if (!value) return @"{\"error\":\"unknown led state, expected on, off, or auto\"}";
        keyboards.led_override = value.intValue;
    }
    return led_status();
}

static void reload(void) {
    NSString *error;
    kid_config *next = [kid_config load:config_path optional:config_optional error:&error];
    if (!next) {
        fprintf(stderr, "kid: keeping the previous config, %s\n", error.UTF8String);
        return;
    }
    config = next;
    fprintf(stderr, "kid: config reloaded\n");
}

int daemon_main(NSString *path, bool optional) {
    signal(SIGPIPE, SIG_IGN);
    signal(SIGCHLD, SIG_IGN);
    signal(SIGHUP, SIG_IGN);

    config_path = path;
    config_optional = optional;
    NSString *error;
    config = [kid_config load:config_path optional:config_optional error:&error];
    if (!config) {
        fprintf(stderr, "kid: %s\n", error.UTF8String);
        return 1;
    }

    remap_caps_lock();

    keyboards = [kid_keyboards new];
    keyboards.on_added = ^{
        remap_caps_lock();
    };

    if (!ipc_serve(^(NSString *request) { return handle(request); })) {
        fprintf(stderr, "kid: could not listen on %s: %s\n", ipc_socket_path().UTF8String, strerror(errno));
        return 1;
    }

    dispatch_source_t hangup = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGHUP, 0, dispatch_get_main_queue());
    dispatch_source_set_event_handler(hangup, ^{
        reload();
    });
    dispatch_resume(hangup);

    NSNotificationCenter *center = NSWorkspace.sharedWorkspace.notificationCenter;
    frontmost_app = NSWorkspace.sharedWorkspace.frontmostApplication.bundleIdentifier;
    [center addObserverForName:NSWorkspaceDidActivateApplicationNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
                        frontmost_app = [note.userInfo[NSWorkspaceApplicationKey] bundleIdentifier];
                    }];
    [center addObserverForName:NSWorkspaceDidWakeNotification
                        object:nil
                         queue:NSOperationQueue.mainQueue
                    usingBlock:^(NSNotification *note) {
                        remap_caps_lock();
                        [keyboards apply_led];
                    }];

    start();
    CFRunLoopRun();
    return 0;
}

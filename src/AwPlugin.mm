// AwWatcherNPP (macOS) — plugin shell (port of Plugin.cs).
//
// Records active file/project/language heartbeats to a local ActivityWatch
// server while Nextpad++ is frontmost and the user is not idle. No document
// contents are captured. BSD 3-Clause; see LICENSE.txt.
#import <Cocoa/Cocoa.h>
#import <CoreGraphics/CoreGraphics.h>
#include <memory>
#include <mutex>
#include <string>
#include <unistd.h>
#include "Scintilla.h" // before the plugin header, or SCNotification is incomplete
#include "NppPluginInterfaceMac.h"
#include "AwCore.h"
#include "AwSettings.h"
#include "AwSettingsPanel.h"

static NppData gNpp;
static AwSettings gSettings;
static std::unique_ptr<AwTracker> gTracker;
static std::unique_ptr<AwWorker> gWorker;
static dispatch_source_t gTimer = nil;
static NSString *gConfigPath = nil;
static bool gInitialized = false;

static std::mutex gStatusGate;              // status is written from the worker thread
static std::string gStatus = "Not initialized.";

static intptr_t npp(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return gNpp._sendMessage ? gNpp._sendMessage(gNpp._nppHandle, msg, w, l) : 0;
}

static long long monotonicMs() {
    return (long long)([[NSProcessInfo processInfo] systemUptime] * 1000.0);
}

// ─────────────────────────────────────────────────────────────────────────────
// Status + bounded log (Report). Never logs file/project names or contents.
// ─────────────────────────────────────────────────────────────────────────────
static void awReport(const std::string &message) {
    {
        std::lock_guard<std::mutex> lock(gStatusGate);
        gStatus = message;
    }
    if (!gConfigPath) return;
    @autoreleasepool {
        NSString *log = [[gConfigPath stringByDeletingPathExtension]
                         stringByAppendingPathExtension:@"log"];
        NSFileManager *fm = [NSFileManager defaultManager];
        NSDictionary *attrs = [fm attributesOfItemAtPath:log error:nil];
        if (attrs && [attrs fileSize] > 128 * 1024)
            [@"" writeToFile:log atomically:NO encoding:NSUTF8StringEncoding error:nil];
        static NSISO8601DateFormatter *iso = nil;
        static dispatch_once_t once;
        dispatch_once(&once, ^{ iso = [NSISO8601DateFormatter new]; });
        NSString *line = [NSString stringWithFormat:@"%@ %s\n",
                          [iso stringFromDate:[NSDate date]], message.c_str()];
        NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:log];
        if (!handle) {
            [line writeToFile:log atomically:NO encoding:NSUTF8StringEncoding error:nil];
            return;
        }
        @try {
            [handle seekToEndOfFile];
            [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
        } @catch (NSException *) {
        } @finally {
            [handle closeFile];
        }
    }
}

static std::string awStatus() {
    std::lock_guard<std::mutex> lock(gStatusGate);
    return gStatus;
}

// ─────────────────────────────────────────────────────────────────────────────
// Host queries
// ─────────────────────────────────────────────────────────────────────────────
static void ensureConfigPath() {
    if (gConfigPath) return;
    char dir[1024];
    dir[0] = '\0';
    npp(NPPM_GETPLUGINSCONFIGDIR, sizeof(dir), (intptr_t)dir);
    NSString *root;
    if (dir[0]) {
        root = [NSString stringWithUTF8String:dir] ?: @"";
    } else {
        NSString *support = NSSearchPathForDirectoriesInDomains(
            NSApplicationSupportDirectory, NSUserDomainMask, YES).firstObject ?: NSHomeDirectory();
        root = [support stringByAppendingPathComponent:@"AwWatcherNPP"];
    }
    gConfigPath = [root stringByAppendingPathComponent:@"AwWatcherNPP.json"];
}

static std::string currentFile() {
    char buf[2048];
    buf[0] = '\0';
    intptr_t ok = npp(NPPM_GETFULLCURRENTPATH, sizeof(buf), (intptr_t)buf);
    if (ok && buf[0]) return std::string(buf);
    // Untitled buffers: this host keeps GETFULLCURRENTPATH empty; 1.1.5+
    // answers the tab name to GETFILENAME (older hosts skip unsaved tabs).
    buf[0] = '\0';
    npp(NPPM_GETFILENAME, sizeof(buf), (intptr_t)buf);
    return std::string(buf);
}

static std::string currentLanguageName() {
    int lang = 0;
    npp(NPPM_GETCURRENTLANGTYPE, 0, (intptr_t)&lang);
    char name[256];
    name[0] = '\0';
    npp(NPPM_GETLANGUAGENAME, (uintptr_t)lang, (intptr_t)name);
    return std::string(name);
}

// ─────────────────────────────────────────────────────────────────────────────
// Sampling
// ─────────────────────────────────────────────────────────────────────────────
static void sample() {
    if (!gWorker || !gTracker) return;
    @autoreleasepool {
        // Divergence from Windows (GetForegroundWindow + GetLastInputInfo):
        // frontmost = our app is active; idle = seconds since the last session
        // input event (keyboard/mouse anywhere, no special permissions).
        double idleFor = CGEventSourceSecondsSinceLastEventType(
            kCGEventSourceStateCombinedSessionState, kCGAnyInputEventType);
        bool active = [NSApp isActive] && idleFor < (double)gSettings.idleSeconds;
        AwActivity activity;
        if (!active) {
            gTracker->observe("", "", false, [NSDate date], monotonicMs(), activity);
            return;
        }
        std::string file = currentFile();
        std::string language = currentLanguageName();
        if (gTracker->observe(file, language.empty() ? "Text" : language, true,
                              [NSDate date], monotonicMs(), activity))
            gWorker->enqueue(activity);
    }
}

static void stopTimer() {
    if (gTimer) {
        dispatch_source_cancel(gTimer);
        gTimer = nil;
    }
}

static void applySettings(AwSettings value) {
    NSString *invalid = value.validate();
    if (invalid) {
        awReport(std::string("Invalid settings: ") + [invalid UTF8String]);
        return;
    }
    stopTimer();
    std::deque<AwActivity> pending;
    if (gWorker) {
        pending = gWorker->takePendingAndStop();
        gWorker.reset();
    }
    gSettings = value;
    gTracker.reset(new AwTracker(value));
    if (!value.enabled) {
        awReport("Tracking stopped by settings; pending observations discarded.");
        return;
    }
    char host[256];
    host[0] = '\0';
    gethostname(host, sizeof(host));
    host[sizeof(host) - 1] = '\0';
    gWorker.reset(new AwWorker(value, host[0] ? host : "mac",
                               [](const std::string &m) { awReport(m); },
                               std::move(pending)));
    gTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
    dispatch_source_set_timer(gTimer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                              NSEC_PER_SEC, NSEC_PER_SEC / 10);
    dispatch_source_set_event_handler(gTimer, ^{ sample(); });
    dispatch_resume(gTimer);
    awReport("Tracking enabled on loopback port " + std::to_string(value.effectivePort()) + ".");
    sample();
}

static void initialize() {
    if (gInitialized) return;
    gInitialized = true;
    ensureConfigPath();
    AwSettings loaded;
    NSString *error = nil;
    if (!AwSettings::load(gConfigPath, loaded, &error)) {
        // Invalid config disables tracking; never silently reset it.
        awReport(std::string("Settings could not be loaded: ") +
                 [(error ?: @"unknown error") UTF8String]);
        return;
    }
    applySettings(loaded);
}

static void shutdown() {
    stopTimer();
    if (gWorker) {
        gWorker->takePendingAndStop(); // joins; pending observations are memory-only
        gWorker.reset();
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// Menu commands
// ─────────────────────────────────────────────────────────────────────────────
static void editSettings() {
    ensureConfigPath();
    AwSettings current = gSettings;
    NSString *warning = nil;
    AwSettings loaded;
    NSString *error = nil;
    if (AwSettings::load(gConfigPath, loaded, &error))
        current = loaded;
    else
        warning = @"Saved settings could not be loaded. Review all values before saving.";
    awShowSettingsDialog(current, [](const AwSettings &value) -> NSString * {
        NSString *saveError = nil;
        if (!value.save(gConfigPath, &saveError))
            return saveError ?: @"Could not save settings. Check that the configuration file is writable.";
        applySettings(value);
        return nil;
    }, warning);
}

static void openDashboard() {
    int port = gSettings.effectivePort();
    NSString *url = [NSString stringWithFormat:@"http://127.0.0.1:%d", port > 0 ? port : 5600];
    [[NSWorkspace sharedWorkspace] openURL:[NSURL URLWithString:url]];
}

static void showStatus() {
    NSAlert *alert = [NSAlert new];
    alert.messageText = @"ActivityWatch watcher";
    alert.informativeText = [NSString stringWithFormat:@"%s\nQueued: %d; dropped: %d\nConfig: %@",
        awStatus().c_str(),
        gWorker ? gWorker->pendingCount() : 0,
        gWorker ? gWorker->dropped() : 0,
        gConfigPath ?: @"(not resolved yet)"];
    [alert runModal];
}

// ─────────────────────────────────────────────────────────────────────────────
// Plugin exports
// ─────────────────────────────────────────────────────────────────────────────
static FuncItem gItems[3];

extern "C" {

NPP_EXPORT void setInfo(struct NppData data) { gNpp = data; }

NPP_EXPORT const char *getName(void) { return "ActivityWatch"; }

NPP_EXPORT FuncItem *getFuncsArray(int *count) {
    const char *labels[3] = { "Settings...", "Open ActivityWatch", "Status" };
    PFUNCPLUGINCMD funcs[3] = { editSettings, openDashboard, showStatus };
    for (int i = 0; i < 3; i++) {
        strncpy(gItems[i]._itemName, labels[i], NPP_MENU_ITEM_SIZE - 1);
        gItems[i]._itemName[NPP_MENU_ITEM_SIZE - 1] = '\0';
        gItems[i]._pFunc = funcs[i];
        gItems[i]._cmdID = 0;
        gItems[i]._init2Check = false;
        gItems[i]._pShKey = nullptr;
    }
    *count = 3;
    return gItems;
}

NPP_EXPORT void beNotified(struct SCNotification *notification) {
    if (!notification) return;
    switch (notification->nmhdr.code) {
        case NPPN_READY:
            initialize();
            break;
        case NPPN_SHUTDOWN:
            shutdown();
            break;
        case NPPN_FILESAVED:
        case NPPN_BUFFERACTIVATED:
        case NPPN_LANGCHANGED:
        case SCN_CHARADDED:
        case SCN_UPDATEUI:
        case SCN_MODIFIED:
            sample();
            break;
        default:
            break;
    }
}

NPP_EXPORT intptr_t messageProc(uint32_t message, uintptr_t wParam, intptr_t lParam) {
    (void)message; (void)wParam; (void)lParam;
    return 1;
}

} // extern "C"

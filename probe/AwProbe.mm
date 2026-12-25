// Throwaway in-app probe for AwWatcherNPP.macos. See PROBE.md for the run
// recipe. Runs a mini aw-server on 127.0.0.1:5666 and asserts the plugin's
// heartbeats. Log: /tmp/claude-502/aw-probe/aw-probe.log.
#import <Cocoa/Cocoa.h>
#include <unistd.h>
#include <string>
#include "Scintilla.h"
#include "NppPluginInterfaceMac.h"
#include "MiniAwServer.h"

#define DIR_ "/tmp/claude-502/aw-probe"
#define F_SRC DIR_ "/aw-test.c"

static NppData gNpp;
static FILE *gLog = nullptr;
static int gFail = 0;
static MiniAwServer gServer;

static void P(bool ok, const char *what) {
    if (!ok) gFail++;
    fprintf(gLog, "[%s] %s\n", ok ? "PASS" : "FAIL", what);
    fflush(gLog);
}
static intptr_t npp(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return gNpp._sendMessage(gNpp._nppHandle, msg, w, l);
}
static intptr_t sci(uint32_t msg, uintptr_t w = 0, intptr_t l = 0) {
    return gNpp._sendMessage(gNpp._scintillaMainHandle, msg, w, l);
}

static void runStep(int step);
static void next(int step, double delay) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ runStep(step); });
}

static void runStep(int step) {
    switch (step) {
    case 0: {
        gLog = fopen(DIR_ "/aw-probe.log", "w");
        if (!gLog) return;
        P(gServer.start(5666, nullptr), "mini aw-server started on 127.0.0.1:5666");
        P(npp(NPPM_DOOPEN, 0, (intptr_t)F_SRC) == 1, "DOOPEN aw-test.c");
        // Nudge activity: an edit fires SCN_MODIFIED; the 1s timer keeps sampling.
        sci(SCI_SETTEXT, 0, (intptr_t)"int main(void) { return 0; }\n");
        next(1, 6.0);
        break;
    }
    case 1: {
        auto reqs = gServer.requests();
        fprintf(gLog, "  %zu requests received\n", reqs.size());
        char host[256]; host[0] = '\0';
        gethostname(host, sizeof(host));
        std::string bucket = std::string("/api/0/buckets/aw-watcher-notepadpp_") + host;
        bool bucketSeen = false, typedRight = false;
        int heartbeats = 0;
        bool fileRight = false, titleRight = false, langSeen = false, firstPulseZero = false;
        for (auto &r : reqs) {
            if (r.method != "POST") continue;
            if (r.path.rfind(bucket, 0) == 0 && r.path.find("/heartbeat") == std::string::npos) {
                bucketSeen = true;
                typedRight = r.body.find("app.editor.activity") != std::string::npos;
            }
            if (r.path.find("/heartbeat") != std::string::npos) {
                heartbeats++;
                if (heartbeats == 1)
                    firstPulseZero = r.path.find("pulsetime=0") != std::string::npos;
                if (r.body.find("aw-test.c") != std::string::npos) fileRight = true;
                if (r.body.find("\"title\":\"aw-test.c\"") != std::string::npos) titleRight = true;
                if (r.body.find("\"language\":\"") != std::string::npos &&
                    r.body.find("\"language\":\"\"") == std::string::npos) langSeen = true;
            }
        }
        P(bucketSeen, "bucket was created with the hostname bucket id");
        P(typedRight, "bucket type is app.editor.activity");
        P(heartbeats >= 2, "at least two heartbeats arrived");
        P(firstPulseZero, "first heartbeat starts an interval (pulsetime=0)");
        P(fileRight, "heartbeat data.file carries the open file");
        P(titleRight, "heartbeat title is the basename");
        P(langSeen, "heartbeat language is non-empty");
        if (reqs.size() && heartbeats) {
            for (auto &r : reqs)
                if (r.path.find("/heartbeat") != std::string::npos) {
                    fprintf(gLog, "  sample heartbeat: %.300s\n", r.body.c_str());
                    break;
                }
        }
        sci(SCI_SETSAVEPOINT);
        npp(NPPM_MENUCOMMAND, 0, 41003 /* IDM_FILE_CLOSE */);
        next(2, 1.0);
        break;
    }
    case 2: {
        gServer.stop();
        fprintf(gLog, "RESULT: %s\n", gFail == 0 ? "ALL PASS" : "FAILURES");
        fclose(gLog);
        gLog = nullptr;
        FILE *done = fopen(DIR_ "/aw-probe-done", "w");
        if (done) fclose(done);
        break;
    }
    }
}

static void noop(void) {}
static FuncItem gItems[1];

extern "C" {
NPP_EXPORT void setInfo(struct NppData d) { gNpp = d; }
NPP_EXPORT const char *getName(void) { return "AwProbe"; }
NPP_EXPORT FuncItem *getFuncsArray(int *count) {
    strncpy(gItems[0]._itemName, "AwProbe noop", sizeof(gItems[0]._itemName) - 1);
    gItems[0]._pFunc = noop;
    *count = 1;
    return gItems;
}
NPP_EXPORT void beNotified(struct SCNotification *n) {
    if (n && n->nmhdr.code == NPPN_READY) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ runStep(0); });
    }
}
NPP_EXPORT intptr_t messageProc(uint32_t, uintptr_t, intptr_t) { return 1; }
}

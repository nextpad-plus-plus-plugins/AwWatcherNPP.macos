// Offline unit harness for AwWatcherNPP core: tracker, project resolver,
// settings round-trip, client protocol against a loopback mini server, worker
// ordering/backoff. Prints [PASS]/[FAIL] lines; exit code = failure count.
#import <Foundation/Foundation.h>
#include <cstdio>
#include <string>
#include "AwCore.h"
#include "AwSettings.h"
#include "MiniAwServer.h"

static int gFail = 0;
static void check(bool ok, const char *what) {
    printf("[%s] %s\n", ok ? "PASS" : "FAIL", what);
    if (!ok) gFail++;
}

static NSString *tmpDir() {
    NSString *dir = [NSTemporaryDirectory()
        stringByAppendingPathComponent:[NSString stringWithFormat:@"awtest-%d", getpid()]];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

static void testTracker() {
    AwSettings s;
    s.frequencySeconds = 5;
    s.languages["tpl"] = "Template";
    AwTracker t(s);
    AwActivity a;
    NSDate *now = [NSDate date];
    check(t.observe("/p/a.c", "C", true, now, 1000, a), "tracker: first observation emits");
    check(a.startsInterval, "tracker: first observation starts an interval");
    check(!t.observe("/p/a.c", "C", true, now, 3000, a), "tracker: same file within frequency suppressed");
    check(t.observe("/p/b.c", "C", true, now, 3500, a), "tracker: file change emits immediately");
    check(!a.startsInterval, "tracker: quick file change does not restart the interval");
    check(t.observe("/p/b.c", "C", true, now, 3500 + 7000, a) && a.startsInterval,
          "tracker: gap over frequency+1 restarts the interval");
    check(t.observe("/p/x.tpl", "PHP", true, now, 20000, a) && a.language == "Template",
          "tracker: extension override replaces the host language");
    check(!t.observe("", "", false, now, 30000, a), "tracker: inactive emits nothing");
    check(t.observe("/p/x.tpl", "PHP", true, now, 30500, a),
          "tracker: observation after inactivity emits (last cleared)");
}

static void testProjectResolver() {
    NSString *root = tmpDir();
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *gitRepo = [root stringByAppendingPathComponent:@"repo/sub/dir"];
    [fm createDirectoryAtPath:gitRepo withIntermediateDirectories:YES attributes:nil error:nil];
    [fm createDirectoryAtPath:[root stringByAppendingPathComponent:@"repo/.git"]
  withIntermediateDirectories:YES attributes:nil error:nil];
    std::string repo([[root stringByAppendingPathComponent:@"repo"] UTF8String]);
    std::string deep([[gitRepo stringByAppendingPathComponent:@"f.c"] UTF8String]);
    check(awResolveProject(deep) == repo, "resolver: nested file finds the .git root");

    NSString *wtDir = [root stringByAppendingPathComponent:@"wt"];
    [fm createDirectoryAtPath:wtDir withIntermediateDirectories:YES attributes:nil error:nil];
    [@"gitdir: /x" writeToFile:[wtDir stringByAppendingPathComponent:@".git"]
                    atomically:YES encoding:NSUTF8StringEncoding error:nil];
    check(awResolveProject(std::string([wtDir UTF8String]) + "/f.c") ==
          std::string([wtDir UTF8String]),
          "resolver: a .git FILE (worktree) counts as a root");

    NSString *plain = [root stringByAppendingPathComponent:@"plain"];
    [fm createDirectoryAtPath:plain withIntermediateDirectories:YES attributes:nil error:nil];
    check(awResolveProject(std::string([plain UTF8String]) + "/f.c") ==
          std::string([plain UTF8String]),
          "resolver: no marker falls back to the file's directory");
    check(awResolveProject("new 1") == "", "resolver: unsaved buffers resolve to empty");
}

static void testSettings() {
    NSString *path = [tmpDir() stringByAppendingPathComponent:@"cfg/AwWatcherNPP.json"];
    AwSettings missing;
    NSString *err = nil;
    check(AwSettings::load(path, missing, &err) && err == nil,
          "settings: missing file creates defaults and loads");
    check([[NSFileManager defaultManager] fileExistsAtPath:path],
          "settings: defaults were written to disk");
    AwSettings custom = missing;
    custom.port = 5700;
    custom.testing = true;
    custom.payloadMode = "extended";
    custom.includeFilename = true;
    custom.languages[".TPL"] = "Template"; // normalizes: dot stripped, lowercased
    check(custom.validate() == nil, "settings: valid custom settings validate");
    check(custom.languages.count("tpl") == 1, "settings: language key normalized to lowercase");
    check(custom.effectivePort() == 5700,
          "settings: explicit non-default port wins over testing");
    AwSettings defaultTesting;
    defaultTesting.testing = true;
    check(defaultTesting.effectivePort() == 5666, "settings: testing maps 5600 to 5666");
    check(custom.save(path, &err) && err == nil, "settings: save succeeds");
    AwSettings loaded;
    check(AwSettings::load(path, loaded, &err) && err == nil, "settings: reload succeeds");
    check(loaded.port == 5700 && loaded.payloadMode == "extended" &&
          loaded.includeFilename && loaded.languages.at("tpl") == "Template",
          "settings: round-trip preserves values");
    AwSettings bad;
    bad.pulseTimeSeconds = 2;
    bad.frequencySeconds = 5;
    check(bad.validate() != nil, "settings: pulse below frequency rejected");
    std::map<std::string, std::string> out;
    check(awBuildLanguages({{"py", "Python"}, {"PY", "Python2"}}, out) != nil,
          "settings: duplicate extensions rejected");
    check(awBuildLanguages({{"a/b", "X"}}, out) != nil, "settings: separators rejected");
    check(awBuildLanguages({{"", ""}, {"go", "Go"}}, out) == nil && out.size() == 1,
          "settings: blank rows skipped");
}

static void testClient() {
    const int port = 56701;
    static int bucketPosts;
    bucketPosts = 0;
    MiniAwServer server;
    bool up = server.start(port, [&](const MiniRequest &req, std::string &body) -> int {
        if (req.method == "POST" && req.path.find("/heartbeat") == std::string::npos) {
            bucketPosts++;
            return bucketPosts == 1 ? 200 : 304; // second run: bucket exists
        }
        if (req.method == "GET") {
            body = "{\"type\":\"app.editor.activity\"}";
            return 200;
        }
        return 200;
    });
    check(up, "client: mini server started");
    AwSettings s;
    s.port = port;
    s.payloadMode = "extended";
    s.includeFilename = true;
    s.includeProjectName = true;
    AwClient client(s, "testhost");
    AwActivity a;
    a.timestamp = [NSDate dateWithTimeIntervalSince1970:1766620800]; // fixed instant
    a.file = "/tmp/proj/main.c";
    a.language = "C";
    a.startsInterval = true;
    check(client.send(a) == "", "client: first send (bucket create + heartbeat) succeeds");
    auto reqs = server.requests();
    check(reqs.size() == 2, "client: exactly bucket POST + heartbeat POST");
    bool bucketOk = reqs.size() >= 1 &&
        reqs[0].path == "/api/0/buckets/aw-watcher-notepadpp_testhost" &&
        reqs[0].body.find("\"type\":\"app.editor.activity\"") != std::string::npos;
    check(bucketOk, "client: bucket id and type are correct");
    bool hbOk = reqs.size() >= 2 &&
        reqs[1].path.find("/heartbeat?pulsetime=0") != std::string::npos &&
        reqs[1].body.find("\"file\":\"\\/tmp\\/proj\\/main.c\"") != std::string::npos &&
        reqs[1].body.find("\"language\":\"C\"") != std::string::npos &&
        reqs[1].body.find("\"title\":\"main.c\"") != std::string::npos &&
        reqs[1].body.find("\"filename\":\"main.c\"") != std::string::npos &&
        reqs[1].body.find("\"duration\":0") != std::string::npos &&
        reqs[1].body.find("2025-12-") != std::string::npos;
    check(hbOk, "client: heartbeat payload fields + pulsetime=0 on interval start");
    a.startsInterval = false;
    check(client.send(a) == "", "client: second heartbeat succeeds");
    reqs = server.requests();
    check(reqs.size() == 3 && reqs[2].path.find("pulsetime=20") != std::string::npos,
          "client: pulsetime uses the configured merge gap");

    // New client against an existing bucket: POST 304 -> GET verify -> heartbeat.
    AwClient second(s, "testhost");
    check(second.send(a) == "", "client: 304 bucket + GET type verification succeeds");

    // Title privacy: unsaved label and disabled file field.
    AwSettings priv = s;
    priv.includeFile = false;
    AwClient privClient(priv, "testhost");
    NSDictionary *data = privClient.buildData(a);
    check([data[@"file"] isEqualToString:@""] &&
          [data[@"title"] isEqualToString:@"Activity (context unavailable)"],
          "client: IncludeFile=off empties file and anonymizes title");
    server.stop();
}

static void testClientUnsavedTitle() {
    AwSettings s;
    AwClient client(s, "h");
    AwActivity unsaved;
    unsaved.file = "new 1";
    unsaved.language = "Text";
    NSDictionary *data = client.buildData(unsaved);
    check([data[@"title"] isEqualToString:@"new 1 [unsaved]"],
          "client: unsaved tab title carries [unsaved]");
    check([data[@"project"] isEqualToString:@""], "client: unsaved tab has empty project");
}

static void testWorker() {
    const int port = 56702;
    MiniAwServer server;
    static std::atomic<bool> failing;
    failing = true;
    server.start(port, [&](const MiniRequest &, std::string &) -> int {
        return failing ? 500 : 200;
    });
    AwSettings s;
    s.port = port;
    s.queueCapacity = 2;
    std::atomic<int> reports{0};
    {
        AwWorker worker(s, "h", [&](const std::string &) { reports++; }, {});
        AwActivity a;
        a.timestamp = [NSDate date];
        a.language = "C";
        a.file = "/tmp/1.c";
        worker.enqueue(a);
        a.file = "/tmp/2.c";
        worker.enqueue(a);
        a.file = "/tmp/3.c"; // over capacity -> dropped
        worker.enqueue(a);
        usleep(300 * 1000);
        check(worker.dropped() == 1, "worker: overflow drops the newest event");
        check(worker.pendingCount() == 2, "worker: queue bounded at capacity");
        check(reports.load() >= 1, "worker: failure path reports unavailability");
        failing = false;
        for (int i = 0; i < 60 && worker.pendingCount() > 0; i++) usleep(100 * 1000);
        check(worker.pendingCount() == 0, "worker: queue drains after recovery");
        auto reqs = server.requests();
        // Find the two successful heartbeats, in order (1.c then 2.c).
        std::string all;
        for (auto &r : reqs) all += r.path + " " + r.body + "\n";
        size_t p1 = all.find("1.c"), p2 = all.find("2.c"), p3 = all.find("3.c");
        check(p1 != std::string::npos && p2 != std::string::npos && p1 < p2,
              "worker: order preserved across retries");
        check(p3 == std::string::npos, "worker: dropped event never sent");
        AwActivity last;
        last.timestamp = [NSDate date];
        last.file = "/tmp/4.c";
        last.language = "C";
        worker.enqueue(last);
        usleep(400 * 1000);
        auto after = server.requests();
        bool gapFlag = false;
        for (auto &r : after)
            if (r.body.find("4.c") != std::string::npos &&
                r.path.find("pulsetime=0") != std::string::npos)
                gapFlag = true;
        check(gapFlag, "worker: event after a drop gap starts a new interval");
    }
    server.stop();
}

int main() {
    @autoreleasepool {
        testTracker();
        testProjectResolver();
        testSettings();
        testClient();
        testClientUnsavedTitle();
        testWorker();
        printf("RESULT: %s (%d failures)\n", gFail == 0 ? "ALL PASS" : "FAILURES", gFail);
    }
    return gFail;
}

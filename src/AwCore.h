// AwWatcherNPP (macOS) — tracker, project resolver, ActivityWatch client and
// the ordered heartbeat worker (ports of Tracking.cs / ActivityWatchClient.cs).
// BSD 3-Clause; see LICENSE.txt.
#pragma once
#import <Foundation/Foundation.h>
#include <condition_variable>
#include <deque>
#include <functional>
#include <mutex>
#include <string>
#include <thread>
#include "AwSettings.h"

struct AwActivity {
    NSDate *timestamp = nil;        // wall clock, sent as UTC ISO-8601 (ms)
    std::string file;               // full path, or tab label for unsaved
    std::string language;           // "Text" when unknown
    bool startsInterval = false;    // pulsetime=0 -> new interval at the server
};

// Host-independent throttling (ActivityTracker). Not thread-safe; main thread only.
class AwTracker {
public:
    explicit AwTracker(const AwSettings &settings) : _settings(settings) {}
    // Returns true and fills out when a heartbeat should be sent.
    bool observe(const std::string &file, const std::string &language, bool active,
                 NSDate *timestamp, long long monotonicMs, AwActivity &out);
private:
    const AwSettings _settings;
    bool _hasLast = false;
    std::string _lastFile, _lastLanguage;
    long long _lastTick = 0;
};

// Nearest VCS root (.git/.hg/.svn, dir or file) above a saved file; the file's
// directory when none; "" for unsaved buffers (ProjectResolver.Resolve).
std::string awResolveProject(const std::string &file);

// Loopback REST client for aw-server. All calls are synchronous and run on the
// worker thread only. Errors come back as a message; "" means success.
class AwClient {
public:
    AwClient(const AwSettings &settings, const std::string &hostname);
    // Sends one heartbeat, creating/verifying the bucket first when needed.
    // Returns "" on success, else a short failure description (retryable).
    std::string send(const AwActivity &activity);
    // Exposed for unit tests: the event "data" payload as a JSON-able dict.
    NSDictionary *buildData(const AwActivity &activity) const;
    const std::string &bucketPath() const { return _bucketPath; }
private:
    NSInteger post(NSString *pathAndQuery, NSDictionary *body, std::string &error);
    NSInteger get(NSString *path, NSData **bodyOut, std::string &error);
    AwSettings _settings;
    std::string _hostname;
    std::string _bucketPath;        // "buckets/<escaped id>"
    NSURLSession *_session = nil;
    bool _bucketReady = false;
};

// One background thread preserves event order across connection failures
// (HeartbeatWorker): bounded queue, drop-newest on overflow, 1->30s backoff.
class AwWorker {
public:
    AwWorker(const AwSettings &settings, const std::string &hostname,
             std::function<void(const std::string &)> report,
             std::deque<AwActivity> initialPending);
    ~AwWorker();                        // joins the thread
    void enqueue(const AwActivity &activity);
    int pendingCount();
    int dropped();
    // Stops the thread and hands back the unsent backlog (TakePendingAndDispose).
    std::deque<AwActivity> takePendingAndStop();
private:
    void run();
    AwClient _client;
    std::deque<AwActivity> _pending;
    std::mutex _gate;
    std::condition_variable _wake;
    std::thread _thread;
    std::function<void(const std::string &)> _report;
    int _capacity;
    int _dropped = 0;
    bool _droppedGap = false;
    bool _stop = false;
    bool _disposed = false;
};

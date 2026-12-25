// AwWatcherNPP (macOS) — tracker, project resolver, client, worker.
#import "AwCore.h"
#include <sys/stat.h>

// ─────────────────────────────────────────────────────────────────────────────
// AwTracker — port of ActivityTracker.Observe
// ─────────────────────────────────────────────────────────────────────────────
static std::string lowerExtension(const std::string &file) {
    size_t slash = file.find_last_of('/');
    std::string base = (slash == std::string::npos) ? file : file.substr(slash + 1);
    size_t dot = base.find_last_of('.');
    if (dot == std::string::npos) return "";
    std::string ext = base.substr(dot + 1);
    for (auto &c : ext) c = (char)tolower((unsigned char)c);
    return ext;
}

bool AwTracker::observe(const std::string &file, const std::string &language, bool active,
                        NSDate *timestamp, long long monotonicMs, AwActivity &out) {
    if (!active || file.empty()) { _hasLast = false; return false; }
    std::string lang = language.empty() ? "Text" : language;
    auto custom = _settings.languages.find(lowerExtension(file));
    if (custom != _settings.languages.end()) lang = custom->second;
    if (_hasLast && _lastFile == file && _lastLanguage == lang &&
        monotonicMs - _lastTick < (long long)_settings.frequencySeconds * 1000)
        return false;
    out.timestamp = timestamp;
    out.file = file;
    out.language = lang;
    out.startsInterval = !_hasLast ||
        monotonicMs - _lastTick > (long long)(_settings.frequencySeconds + 1) * 1000;
    _hasLast = true;
    _lastFile = file;
    _lastLanguage = lang;
    _lastTick = monotonicMs;
    return true;
}

// ─────────────────────────────────────────────────────────────────────────────
// awResolveProject — port of ProjectResolver.Resolve
// ─────────────────────────────────────────────────────────────────────────────
static bool pathExists(const std::string &p) {
    struct stat st{};
    return ::stat(p.c_str(), &st) == 0; // dir OR file (.git can be a worktree file)
}

std::string awResolveProject(const std::string &file) {
    if (file.empty() || file[0] != '/') return ""; // unsaved buffers
    size_t slash = file.find_last_of('/');
    std::string start = (slash == 0) ? "/" : file.substr(0, slash);
    static const char *markers[] = { "/.git", "/.hg", "/.svn" };
    for (std::string dir = start;;) {
        for (const char *marker : markers)
            if (pathExists(dir + marker)) return dir;
        if (dir == "/") break;
        size_t up = dir.find_last_of('/');
        dir = (up == 0) ? "/" : dir.substr(0, up);
    }
    return start;
}

// ─────────────────────────────────────────────────────────────────────────────
// AwClient — port of ActivityWatchClient
// ─────────────────────────────────────────────────────────────────────────────
// Refuses redirects away from loopback (AllowAutoRedirect = false equivalent).
@interface AwNoRedirectDelegate : NSObject <NSURLSessionTaskDelegate>
@end
@implementation AwNoRedirectDelegate
- (void)URLSession:(NSURLSession *)session
                  task:(NSURLSessionTask *)task
willPerformHTTPRedirection:(NSHTTPURLResponse *)response
            newRequest:(NSURLRequest *)request
     completionHandler:(void (^)(NSURLRequest *))completionHandler {
    completionHandler(nil);
}
@end

static std::string basenameOf(const std::string &value) {
    // Unsaved tab labels are display text, not necessarily valid paths.
    std::string normalized = value;
    for (auto &c : normalized) if (c == '\\') c = '/';
    size_t slash = normalized.find_last_of('/');
    return (slash == std::string::npos) ? normalized : normalized.substr(slash + 1);
}

static std::string activityTitle(const std::string &file) {
    if (file.empty()) return "Activity (context unavailable)";
    bool savedPath = !file.empty() && file[0] == '/';
    return basenameOf(file) + (savedPath ? "" : " [unsaved]");
}

AwClient::AwClient(const AwSettings &settings, const std::string &hostname)
    : _settings(settings), _hostname(hostname) {
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.connectionProxyDictionary = @{};    // bypass system/corporate proxies
    cfg.timeoutIntervalForRequest = 2.0;
    cfg.timeoutIntervalForResource = 4.0;
    _session = [NSURLSession sessionWithConfiguration:cfg
                                             delegate:[AwNoRedirectDelegate new]
                                        delegateQueue:nil];
    NSString *bucketId = [NSString stringWithFormat:@"aw-watcher-notepadpp_%s", hostname.c_str()];
    // RFC 3986 unreserved set, matching Uri.EscapeDataString on Windows.
    NSMutableCharacterSet *unreserved = [NSMutableCharacterSet alphanumericCharacterSet];
    [unreserved addCharactersInString:@"-._~"];
    NSString *escaped = [bucketId stringByAddingPercentEncodingWithAllowedCharacters:unreserved];
    _bucketPath = std::string("buckets/") + std::string([escaped UTF8String]);
}

// Synchronous request on the calling (worker) thread. Returns the HTTP status,
// or -1 with error filled on a transport failure. Mirrors Post(): statuses other
// than 2xx/304/404 are failures.
NSInteger AwClient::post(NSString *pathAndQuery, NSDictionary *body, std::string &error) {
    error.clear();
    NSString *base = [NSString stringWithFormat:@"http://127.0.0.1:%d/api/0/",
                      _settings.effectivePort()];
    NSURL *url = [NSURL URLWithString:[base stringByAppendingString:pathAndQuery]];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json; charset=utf-8" forHTTPHeaderField:@"Content-Type"];
    NSError *jsonErr = nil;
    NSData *payload = [NSJSONSerialization dataWithJSONObject:body options:0 error:&jsonErr];
    if (!payload) { error = "Cannot encode heartbeat JSON."; return -1; }
    req.HTTPBody = payload;

    __block NSInteger status = -1;
    __block std::string transport;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task = [_session dataTaskWithRequest:req
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *err) {
            if (err) transport = std::string([(err.localizedDescription ?: @"network error") UTF8String]);
            else if ([response isKindOfClass:[NSHTTPURLResponse class]])
                status = ((NSHTTPURLResponse *)response).statusCode;
            dispatch_semaphore_signal(done);
        }];
    [task resume];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    if (status < 0) { error = transport.empty() ? "network error" : transport; return -1; }
    bool success = status >= 200 && status < 300;
    if (!success && status != 304 && status != 404) {
        error = "ActivityWatch HTTP " + std::to_string((long)status);
        return -1;
    }
    return status;
}

NSInteger AwClient::get(NSString *path, NSData **bodyOut, std::string &error) {
    error.clear();
    NSString *base = [NSString stringWithFormat:@"http://127.0.0.1:%d/api/0/",
                      _settings.effectivePort()];
    NSURL *url = [NSURL URLWithString:[base stringByAppendingString:path]];
    __block NSInteger status = -1;
    __block NSData *received = nil;
    __block std::string transport;
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    NSURLSessionDataTask *task = [_session dataTaskWithURL:url
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *err) {
            if (err) transport = std::string([(err.localizedDescription ?: @"network error") UTF8String]);
            else if ([response isKindOfClass:[NSHTTPURLResponse class]]) {
                status = ((NSHTTPURLResponse *)response).statusCode;
                received = data;
            }
            dispatch_semaphore_signal(done);
        }];
    [task resume];
    dispatch_semaphore_wait(done, DISPATCH_TIME_FOREVER);
    if (status < 0) { error = transport.empty() ? "network error" : transport; return -1; }
    if (bodyOut) *bodyOut = received;
    return status;
}

NSDictionary *AwClient::buildData(const AwActivity &activity) const {
    std::string file = _settings.includeFile ? activity.file : "";
    bool wantProject = _settings.includeProjectPath ||
        (_settings.payloadMode == "extended" && _settings.includeProjectName);
    std::string project = wantProject ? awResolveProject(activity.file) : "";
    NSMutableDictionary *data = [NSMutableDictionary dictionary];
    data[@"file"] = [NSString stringWithUTF8String:file.c_str()] ?: @"";
    data[@"project"] = _settings.includeProjectPath
        ? ([NSString stringWithUTF8String:project.c_str()] ?: @"") : @"";
    data[@"language"] = _settings.includeLanguage
        ? ([NSString stringWithUTF8String:activity.language.c_str()] ?: @"") : @"";
    data[@"title"] = [NSString stringWithUTF8String:activityTitle(file).c_str()] ?: @"";
    if (_settings.payloadMode == "extended") {
        if (_settings.includeFilename && _settings.includeFile)
            data[@"filename"] = [NSString stringWithUTF8String:basenameOf(file).c_str()] ?: @"";
        if (_settings.includeProjectName)
            data[@"project_name"] = [NSString stringWithUTF8String:basenameOf(project).c_str()] ?: @"";
    }
    return data;
}

std::string AwClient::send(const AwActivity &activity) {
    @autoreleasepool {
        std::string error;
        NSString *bucket = [NSString stringWithUTF8String:_bucketPath.c_str()];
        if (!_bucketReady) {
            NSInteger status = post(bucket, @{
                @"client": @"aw-watcher-notepadpp",
                @"hostname": [NSString stringWithUTF8String:_hostname.c_str()] ?: @"",
                @"type": @"app.editor.activity",
            }, error);
            if (status < 0) return error;
            if (status == 404) return "Bucket endpoint not found.";
            if (status == 304) {
                NSData *body = nil;
                NSInteger existing = get(bucket, &body, error);
                if (existing < 0) return error;
                if (existing < 200 || existing >= 300)
                    return "Cannot verify existing bucket: HTTP " + std::to_string((long)existing);
                id metadata = body ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
                if (![metadata isKindOfClass:[NSDictionary class]])
                    return "Invalid bucket metadata.";
                id type = ((NSDictionary *)metadata)[@"type"];
                if (![type isKindOfClass:[NSString class]] ||
                    ![(NSString *)type isEqualToString:@"app.editor.activity"])
                    return "Existing bucket has incompatible type.";
            }
            _bucketReady = true;
        }
        static NSDateFormatter *iso = nil;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            iso = [NSDateFormatter new];
            iso.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            iso.timeZone = [NSTimeZone timeZoneWithAbbreviation:@"UTC"];
            iso.dateFormat = @"yyyy-MM-dd'T'HH:mm:ss.SSS'Z'";
        });
        NSDictionary *heartbeat = @{
            @"timestamp": [iso stringFromDate:(activity.timestamp ?: [NSDate date])],
            @"duration": @0,
            @"data": buildData(activity),
        };
        int pulse = activity.startsInterval ? 0 : _settings.pulseTimeSeconds;
        NSString *path = [NSString stringWithFormat:@"%@/heartbeat?pulsetime=%d", bucket, pulse];
        NSInteger result = post(path, heartbeat, error);
        if (result < 0) return error;
        if (result == 404) {
            _bucketReady = false; // server restarted / bucket removed; retry this event
            return "Bucket missing; will recreate it.";
        }
        if (result == 304) return "Unexpected heartbeat response: 304.";
        return "";
    }
}

// ─────────────────────────────────────────────────────────────────────────────
// AwWorker — port of HeartbeatWorker
// ─────────────────────────────────────────────────────────────────────────────
AwWorker::AwWorker(const AwSettings &settings, const std::string &hostname,
                   std::function<void(const std::string &)> report,
                   std::deque<AwActivity> initialPending)
    : _client(settings, hostname),
      _pending(std::move(initialPending)),   // keep an existing backlog even if
      _report(std::move(report)),            // the user reduced the capacity
      _capacity(settings.queueCapacity) {
    _thread = std::thread([this] { run(); });
}

void AwWorker::enqueue(const AwActivity &activity) {
    std::lock_guard<std::mutex> lock(_gate);
    if (_disposed) return;
    if ((int)_pending.size() >= _capacity) {
        // Keep the oldest (possibly in-flight) event; reject newest on overflow.
        _dropped++;
        _droppedGap = true;
        return;
    }
    AwActivity queued = activity;
    if (_droppedGap) queued.startsInterval = true;
    _droppedGap = false;
    _pending.push_back(queued);
    _wake.notify_one();
}

int AwWorker::pendingCount() {
    std::lock_guard<std::mutex> lock(_gate);
    return (int)_pending.size();
}

int AwWorker::dropped() {
    std::lock_guard<std::mutex> lock(_gate);
    return _dropped;
}

void AwWorker::run() {
    int retrySeconds = 1;
    bool recovering = false;
    std::unique_lock<std::mutex> lock(_gate);
    while (!_stop) {
        if (_pending.empty()) {
            _wake.wait_for(lock, std::chrono::seconds(1));
            continue;
        }
        AwActivity next = _pending.front();
        lock.unlock();
        std::string error = _client.send(next);
        lock.lock();
        if (error.empty()) {
            if (!_pending.empty()) _pending.pop_front();
            if (recovering)
                _report("ActivityWatch connection restored; draining queued heartbeats.");
            recovering = false;
            retrySeconds = 1;
        } else {
            if (_stop) break;
            recovering = true;
            _report("ActivityWatch unavailable; queued=" + std::to_string(_pending.size()) +
                    "; retry in " + std::to_string(retrySeconds) + "s.");
            _wake.wait_for(lock, std::chrono::seconds(retrySeconds), [this] { return _stop; });
            retrySeconds = std::min(30, retrySeconds * 2);
        }
    }
}

std::deque<AwActivity> AwWorker::takePendingAndStop() {
    {
        std::lock_guard<std::mutex> lock(_gate);
        if (_disposed) return {};
        _disposed = true;
        _stop = true;
        _wake.notify_all();
    }
    if (_thread.joinable()) _thread.join();
    std::lock_guard<std::mutex> lock(_gate);
    return std::move(_pending);
}

AwWorker::~AwWorker() {
    takePendingAndStop();
}

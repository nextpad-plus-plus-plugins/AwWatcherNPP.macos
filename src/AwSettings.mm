// AwWatcherNPP (macOS) — settings load/save/validate.
#import "AwSettings.h"

static NSString *str(const std::string &s) {
    return [NSString stringWithUTF8String:s.c_str()] ?: @"";
}

NSString *awBuildLanguages(const std::vector<std::pair<std::string, std::string>> &rows,
                           std::map<std::string, std::string> &out) {
    out.clear();
    int rowNo = 0;
    for (const auto &mapping : rows) {
        rowNo++;
        NSString *extension = [str(mapping.first)
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSString *language = [str(mapping.second)
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (extension.length == 0 && language.length == 0) continue;
        if ([extension hasPrefix:@"."]) extension = [extension substringFromIndex:1];
        if (extension.length == 0 || language.length == 0)
            return [NSString stringWithFormat:
                @"Language row %d: enter both an extension and a language.", rowNo];
        static NSCharacterSet *bad;
        static dispatch_once_t once;
        dispatch_once(&once, ^{
            NSMutableCharacterSet *s = [NSMutableCharacterSet characterSetWithCharactersInString:
                @".\\/:*?\"<>|"];
            [s formUnionWithCharacterSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            [s formUnionWithCharacterSet:[NSCharacterSet controlCharacterSet]];
            bad = s;
        });
        if ([extension rangeOfCharacterFromSet:bad].location != NSNotFound)
            return [NSString stringWithFormat:
                @"Language row %d: use one extension, such as py, without wildcards or paths.", rowNo];
        std::string key([extension.lowercaseString UTF8String]);
        if (out.count(key))
            return [NSString stringWithFormat:
                @"Language row %d: extension '%@' is already listed.", rowNo, extension];
        out[key] = std::string([language UTF8String]);
    }
    return nil;
}

NSString *AwSettings::validate() {
    if (payloadMode != "strict" && payloadMode != "extended")
        return @"PayloadMode must be strict or extended.";
    if (port < 1 || port > 65535) return @"Port must be 1–65535.";
    if (frequencySeconds < 1 || frequencySeconds > 60)
        return @"FrequencySeconds must be 1–60.";
    if (pulseTimeSeconds < frequencySeconds || pulseTimeSeconds > 120)
        return @"PulseTimeSeconds must be between FrequencySeconds and 120.";
    if (idleSeconds < frequencySeconds || idleSeconds > 3600)
        return @"IdleSeconds must be between FrequencySeconds and 3600.";
    if (queueCapacity < 1 || queueCapacity > 10000)
        return @"QueueCapacity must be 1–10000.";
    std::vector<std::pair<std::string, std::string>> rows(languages.begin(), languages.end());
    std::map<std::string, std::string> rebuilt;
    NSString *err = awBuildLanguages(rows, rebuilt);
    if (err) return err;
    languages = std::move(rebuilt);
    return nil;
}

bool AwSettings::save(NSString *path, NSString **error) const {
    NSMutableDictionary *langs = [NSMutableDictionary dictionary];
    for (const auto &kv : languages) langs[str(kv.first)] = str(kv.second);
    NSDictionary *dict = @{
        @"Enabled": @(enabled),
        @"PayloadMode": str(payloadMode),
        @"IncludeFile": @(includeFile),
        @"IncludeProjectPath": @(includeProjectPath),
        @"IncludeLanguage": @(includeLanguage),
        @"IncludeFilename": @(includeFilename),
        @"IncludeProjectName": @(includeProjectName),
        @"Port": @(port),
        @"Testing": @(testing),
        @"FrequencySeconds": @(frequencySeconds),
        @"PulseTimeSeconds": @(pulseTimeSeconds),
        @"IdleSeconds": @(idleSeconds),
        @"QueueCapacity": @(queueCapacity),
        @"Languages": langs,
    };
    NSError *jsonErr = nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:dict
                                                   options:NSJSONWritingPrettyPrinted
                                                     error:&jsonErr];
    if (!data) {
        if (error) *error = jsonErr.localizedDescription ?: @"Cannot encode settings.";
        return false;
    }
    NSString *dir = [path stringByDeletingLastPathComponent];
    NSError *fsErr = nil;
    if (![[NSFileManager defaultManager] createDirectoryAtPath:dir
                                   withIntermediateDirectories:YES
                                                    attributes:nil
                                                         error:&fsErr]) {
        if (error) *error = fsErr.localizedDescription ?: @"Cannot create the settings folder.";
        return false;
    }
    if (![data writeToFile:path options:NSDataWritingAtomic error:&fsErr]) {
        if (error) *error = fsErr.localizedDescription ?: @"Cannot write the settings file.";
        return false;
    }
    if (error) *error = nil;
    return true;
}

static bool readBool(NSDictionary *d, NSString *key, bool fallback) {
    id v = d[key];
    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : fallback;
}
static int readInt(NSDictionary *d, NSString *key, int fallback) {
    id v = d[key];
    return [v respondsToSelector:@selector(intValue)] ? [v intValue] : fallback;
}

bool AwSettings::load(NSString *path, AwSettings &out, NSString **error) {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:path]) {
        AwSettings defaults;
        if (!defaults.save(path, error)) return false;
    }
    NSError *readErr = nil;
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&readErr];
    if (!data) {
        if (error) *error = readErr.localizedDescription ?: @"Cannot read the settings file.";
        return false;
    }
    NSError *jsonErr = nil;
    id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:&jsonErr];
    if (![parsed isKindOfClass:[NSDictionary class]]) {
        if (error) *error = @"Settings must be a JSON object.";
        return false;
    }
    NSDictionary *d = parsed;
    AwSettings s;
    s.enabled = readBool(d, @"Enabled", true);
    id mode = d[@"PayloadMode"];
    if ([mode isKindOfClass:[NSString class]]) s.payloadMode = [(NSString *)mode UTF8String];
    s.includeFile = readBool(d, @"IncludeFile", true);
    s.includeProjectPath = readBool(d, @"IncludeProjectPath", false);
    s.includeLanguage = readBool(d, @"IncludeLanguage", true);
    s.includeFilename = readBool(d, @"IncludeFilename", false);
    s.includeProjectName = readBool(d, @"IncludeProjectName", false);
    s.port = readInt(d, @"Port", 5600);
    s.testing = readBool(d, @"Testing", false);
    s.frequencySeconds = readInt(d, @"FrequencySeconds", 5);
    s.pulseTimeSeconds = readInt(d, @"PulseTimeSeconds", 20);
    s.idleSeconds = readInt(d, @"IdleSeconds", 180);
    s.queueCapacity = readInt(d, @"QueueCapacity", 1000);
    id langs = d[@"Languages"];
    if ([langs isKindOfClass:[NSDictionary class]]) {
        for (id key in (NSDictionary *)langs) {
            id value = ((NSDictionary *)langs)[key];
            if ([key isKindOfClass:[NSString class]] && [value isKindOfClass:[NSString class]])
                s.languages[std::string([(NSString *)key UTF8String])] =
                    std::string([(NSString *)value UTF8String]);
        }
    }
    NSString *invalid = s.validate();
    if (invalid) {
        if (error) *error = invalid;
        return false;
    }
    out = s;
    if (error) *error = nil;
    return true;
}

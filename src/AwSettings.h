// AwWatcherNPP (macOS) — settings model, JSON-compatible with the Windows
// plugin's AwWatcherNPP.json (same PascalCase keys, same validation rules).
// BSD 3-Clause; see LICENSE.txt.
#pragma once
#import <Foundation/Foundation.h>
#include <map>
#include <string>
#include <utility>
#include <vector>

struct AwSettings {
    bool enabled = true;
    std::string payloadMode = "strict";   // "strict" | "extended"
    bool includeFile = true;
    bool includeProjectPath = false;
    bool includeLanguage = true;
    bool includeFilename = false;
    bool includeProjectName = false;
    int port = 5600;
    bool testing = false;
    int frequencySeconds = 5;
    int pulseTimeSeconds = 20;
    int idleSeconds = 180;
    int queueCapacity = 1000;
    // lowercase extension (no dot) -> language name
    std::map<std::string, std::string> languages;

    int effectivePort() const { return (testing && port == 5600) ? 5666 : port; }

    // nil = valid; otherwise the first validation error (mirrors Settings.Validate()).
    NSString *validate();

    // Atomic save (temp + rename). nil error on success.
    bool save(NSString *path, NSString **error) const;

    // Loads path; when the file is missing, writes defaults first (as on Windows).
    // false + *error on unreadable/invalid JSON or failed validation.
    static bool load(NSString *path, AwSettings &out, NSString **error);
};

// UI rows -> validated language map (mirrors Settings.BuildLanguages: trims,
// strips one leading dot, rejects empty halves / separators / duplicates).
// nil = ok.
NSString *awBuildLanguages(const std::vector<std::pair<std::string, std::string>> &rows,
                           std::map<std::string, std::string> &out);

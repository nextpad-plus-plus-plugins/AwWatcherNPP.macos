// AwWatcherNPP (macOS) — modal settings window (port of SettingsForm.cs).
#pragma once
#import <Cocoa/Cocoa.h>
#include <functional>
#include "AwSettings.h"

// Shows the settings dialog modally. `save` persists + applies the validated
// settings and returns nil on success or an error message to show in place.
// `warning` (may be nil) pre-fills the error line, as on Windows when the
// saved settings could not be loaded.
void awShowSettingsDialog(const AwSettings &current,
                          std::function<NSString *(const AwSettings &)> save,
                          NSString *warning);

// AwWatcherNPP (macOS) — modal settings window.
//
// AppKit rebuild of the Windows SettingsForm: connection/tracking numbers,
// payload mode + privacy toggles, an editable extension->language table,
// an inline error line and Save/Cancel. Shown with [NSApp runModalForWindow:].
#import "AwSettingsPanel.h"
#include <string>
#include <vector>

@interface AwSettingsController : NSObject <NSTableViewDataSource, NSTableViewDelegate,
                                            NSWindowDelegate, NSTextFieldDelegate>
@property(strong) NSWindow *window;
@property(strong) NSTextField *portField, *frequencyField, *pulseField, *idleField, *capacityField;
@property(strong) NSButton *testingCheck, *enabledCheck, *fileCheck, *projectPathCheck,
                           *languageCheck, *filenameCheck, *projectNameCheck;
@property(strong) NSPopUpButton *modePopup;
@property(strong) NSTextField *endpointLabel, *errorLabel;
@property(strong) NSTableView *table;
@property(strong) NSMutableArray<NSMutableArray<NSString *> *> *rows;
@end

static AwSettingsController *sController = nil; // strong while the dialog is up
static std::function<NSString *(const AwSettings &)> sSave;

static NSTextField *awLabel(NSString *text) {
    NSTextField *l = [NSTextField labelWithString:text];
    l.translatesAutoresizingMaskIntoConstraints = NO;
    return l;
}

static NSTextField *awNumberField(long value, long min, long max, NSString *tooltip) {
    NSTextField *f = [NSTextField textFieldWithString:[NSString stringWithFormat:@"%ld", value]];
    NSNumberFormatter *fmt = [NSNumberFormatter new];
    fmt.numberStyle = NSNumberFormatterNoStyle;
    fmt.minimum = @(min);
    fmt.maximum = @(max);
    f.formatter = fmt;
    f.toolTip = tooltip;
    f.alignment = NSTextAlignmentRight;
    f.translatesAutoresizingMaskIntoConstraints = NO;
    [f.widthAnchor constraintEqualToConstant:92].active = YES;
    return f;
}

@implementation AwSettingsController

- (int)intFrom:(NSTextField *)field fallback:(int)fallback {
    NSString *t = [field.stringValue stringByTrimmingCharactersInSet:
                   [NSCharacterSet whitespaceCharacterSet]];
    return t.length ? (int)t.integerValue : fallback;
}

- (void)updateEndpoint {
    int port = [self intFrom:self.portField fallback:5600];
    int effective = (self.testingCheck.state == NSControlStateValueOn && port == 5600) ? 5666 : port;
    self.endpointLabel.stringValue = [NSString stringWithFormat:@"127.0.0.1:%d", effective];
}

- (void)updatePayloadEnables {
    BOOL extended = [self.modePopup.titleOfSelectedItem isEqualToString:@"extended"];
    self.filenameCheck.enabled = extended && self.fileCheck.state == NSControlStateValueOn;
    self.projectNameCheck.enabled = extended;
}

- (void)controlTextDidChange:(NSNotification *)note {
    if (note.object == self.portField) [self updateEndpoint];
}

// ── table ────────────────────────────────────────────────────────────────────
- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView {
    return (NSInteger)self.rows.count;
}

- (NSView *)tableView:(NSTableView *)tableView
   viewForTableColumn:(NSTableColumn *)column
                  row:(NSInteger)row {
    NSTextField *field = [tableView makeViewWithIdentifier:column.identifier owner:self];
    if (!field) {
        field = [NSTextField textFieldWithString:@""];
        field.identifier = column.identifier;
        field.bezeled = NO;
        field.drawsBackground = NO;
        field.editable = YES;
        field.target = self;
        field.action = @selector(cellEdited:);
        [field.cell setSendsActionOnEndEditing:YES];
    }
    NSInteger col = [column.identifier isEqualToString:@"ext"] ? 0 : 1;
    field.stringValue = self.rows[(NSUInteger)row][(NSUInteger)col] ?: @"";
    return field;
}

- (void)cellEdited:(NSTextField *)sender {
    NSInteger row = [self.table rowForView:sender];
    if (row < 0 || row >= (NSInteger)self.rows.count) return;
    NSInteger col = [sender.identifier isEqualToString:@"ext"] ? 0 : 1;
    self.rows[(NSUInteger)row][(NSUInteger)col] = sender.stringValue ?: @"";
}

- (void)addRow:(id)sender {
    [self.rows addObject:[@[ @"", @"" ] mutableCopy]];
    [self.table reloadData];
    NSInteger row = (NSInteger)self.rows.count - 1;
    [self.table selectRowIndexes:[NSIndexSet indexSetWithIndex:(NSUInteger)row]
            byExtendingSelection:NO];
    [self.table editColumn:0 row:row withEvent:nil select:YES];
}

- (void)removeRows:(id)sender {
    [self.window makeFirstResponder:self.table]; // commit any in-progress edit
    NSIndexSet *selected = self.table.selectedRowIndexes;
    if (!selected.count) return;
    [selected enumerateIndexesWithOptions:NSEnumerationReverse
                               usingBlock:^(NSUInteger idx, BOOL *stop) {
        if (idx < self.rows.count) [self.rows removeObjectAtIndex:idx];
    }];
    [self.table reloadData];
}

// ── buttons ──────────────────────────────────────────────────────────────────
- (BOOL)readInto:(AwSettings &)value error:(NSString **)error {
    [self.window makeFirstResponder:nil]; // end any in-progress cell edit
    value.enabled = self.enabledCheck.state == NSControlStateValueOn;
    value.payloadMode = std::string([self.modePopup.titleOfSelectedItem UTF8String]);
    value.includeFile = self.fileCheck.state == NSControlStateValueOn;
    value.includeProjectPath = self.projectPathCheck.state == NSControlStateValueOn;
    value.includeLanguage = self.languageCheck.state == NSControlStateValueOn;
    value.includeFilename = self.filenameCheck.state == NSControlStateValueOn;
    value.includeProjectName = self.projectNameCheck.state == NSControlStateValueOn;
    value.port = [self intFrom:self.portField fallback:0];
    value.testing = self.testingCheck.state == NSControlStateValueOn;
    value.frequencySeconds = [self intFrom:self.frequencyField fallback:0];
    value.pulseTimeSeconds = [self intFrom:self.pulseField fallback:0];
    value.idleSeconds = [self intFrom:self.idleField fallback:0];
    value.queueCapacity = [self intFrom:self.capacityField fallback:0];
    std::vector<std::pair<std::string, std::string>> rowPairs;
    for (NSArray<NSString *> *row in self.rows)
        rowPairs.emplace_back(std::string([row[0] UTF8String]), std::string([row[1] UTF8String]));
    NSString *langErr = awBuildLanguages(rowPairs, value.languages);
    if (langErr) { if (error) *error = langErr; return NO; }
    NSString *invalid = value.validate();
    if (invalid) { if (error) *error = invalid; return NO; }
    return YES;
}

- (void)saveClicked:(id)sender {
    AwSettings value;
    NSString *error = nil;
    if (![self readInto:value error:&error]) {
        self.errorLabel.stringValue = error ?: @"Invalid settings.";
        return;
    }
    NSString *saveError = sSave ? sSave(value) : nil;
    if (saveError) {
        self.errorLabel.stringValue = saveError;
        return;
    }
    self.errorLabel.stringValue = @"";
    [NSApp stopModal];
    [self.window close];
}

- (void)cancelClicked:(id)sender {
    [NSApp stopModal];
    [self.window close];
}

- (void)windowWillClose:(NSNotification *)note {
    [NSApp stopModal]; // title-bar close behaves like Cancel
}
@end

void awShowSettingsDialog(const AwSettings &current,
                          std::function<NSString *(const AwSettings &)> save,
                          NSString *warning) {
    if (sController) { // already open: just bring it forward
        [sController.window makeKeyAndOrderFront:nil];
        return;
    }
    sSave = std::move(save);
    AwSettingsController *c = [AwSettingsController new];
    sController = c;

    NSWindow *window = [[NSWindow alloc]
        initWithContentRect:NSMakeRect(0, 0, 620, 620)
                  styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable
                    backing:NSBackingStoreBuffered
                      defer:NO];
    window.title = @"ActivityWatch settings";
    window.releasedWhenClosed = NO;
    window.delegate = c;
    c.window = window;

    // heading
    NSTextField *heading = awLabel(@"ActivityWatch settings");
    heading.font = [NSFont boldSystemFontOfSize:17];
    NSTextField *subtitle = awLabel(@"Track locally. Changes apply when you save.");
    subtitle.textColor = [NSColor secondaryLabelColor];

    // connection & tracking grid
    c.portField = awNumberField(current.port, 1, 65535,
        @"Local ActivityWatch HTTP port; normally 5600.");
    c.portField.delegate = c;
    c.frequencyField = awNumberField(current.frequencySeconds, 1, 60,
        @"Send a heartbeat every 1–60 seconds while focused.");
    c.pulseField = awNumberField(current.pulseTimeSeconds, 1, 120,
        @"Must be at least the heartbeat interval; maximum 120 seconds.");
    c.idleField = awNumberField(current.idleSeconds, 1, 3600,
        @"Pause after this many seconds without input.");
    c.capacityField = awNumberField(current.queueCapacity, 1, 10000,
        @"Maximum pending heartbeats. The queue is kept in memory.");
    c.testingCheck = [NSButton checkboxWithTitle:@"Use testing server (port 5666)"
                                          target:c action:@selector(updateEndpoint)];
    c.testingCheck.state = current.testing ? NSControlStateValueOn : NSControlStateValueOff;
    c.endpointLabel = awLabel(@"");
    c.endpointLabel.textColor = [NSColor secondaryLabelColor];

    NSGridView *grid = [NSGridView gridViewWithViews:@[
        @[ awLabel(@"Server port"), c.portField,
           awLabel(@"Heartbeat interval (s)"), c.frequencyField ],
        @[ awLabel(@"Merge gap (s)"), c.pulseField,
           awLabel(@"Pause after idle (s)"), c.idleField ],
        @[ awLabel(@"Queue capacity"), c.capacityField,
           c.testingCheck, c.endpointLabel ],
    ]];
    grid.rowSpacing = 10;
    grid.columnSpacing = 12;
    grid.translatesAutoresizingMaskIntoConstraints = NO;

    NSBox *connectionBox = [NSBox new];
    connectionBox.title = @"Connection and tracking";
    connectionBox.translatesAutoresizingMaskIntoConstraints = NO;
    // Never assign a stack/grid as contentView — pin it INSIDE the contentView.
    [connectionBox.contentView addSubview:grid];
    [NSLayoutConstraint activateConstraints:@[
        [grid.leadingAnchor constraintEqualToAnchor:connectionBox.contentView.leadingAnchor constant:10],
        [grid.topAnchor constraintEqualToAnchor:connectionBox.contentView.topAnchor constant:6],
        [grid.trailingAnchor constraintLessThanOrEqualToAnchor:connectionBox.contentView.trailingAnchor constant:-10],
        [grid.bottomAnchor constraintEqualToAnchor:connectionBox.contentView.bottomAnchor constant:-8],
    ]];

    // payload rows
    c.modePopup = [NSPopUpButton new];
    [c.modePopup addItemsWithTitles:@[ @"strict", @"extended" ]];
    [c.modePopup selectItemWithTitle:current.payloadMode == "extended" ? @"extended" : @"strict"];
    c.modePopup.target = c;
    c.modePopup.action = @selector(updatePayloadEnables);
    c.enabledCheck = [NSButton checkboxWithTitle:@"Enable tracking" target:nil action:nil];
    c.enabledCheck.state = current.enabled ? NSControlStateValueOn : NSControlStateValueOff;
    c.fileCheck = [NSButton checkboxWithTitle:@"File / title" target:c
                                       action:@selector(updatePayloadEnables)];
    c.fileCheck.state = current.includeFile ? NSControlStateValueOn : NSControlStateValueOff;
    c.projectPathCheck = [NSButton checkboxWithTitle:@"Project path" target:nil action:nil];
    c.projectPathCheck.state = current.includeProjectPath ? NSControlStateValueOn : NSControlStateValueOff;
    c.languageCheck = [NSButton checkboxWithTitle:@"Language" target:nil action:nil];
    c.languageCheck.state = current.includeLanguage ? NSControlStateValueOn : NSControlStateValueOff;
    c.filenameCheck = [NSButton checkboxWithTitle:@"Filename" target:nil action:nil];
    c.filenameCheck.state = current.includeFilename ? NSControlStateValueOn : NSControlStateValueOff;
    c.projectNameCheck = [NSButton checkboxWithTitle:@"Project name" target:nil action:nil];
    c.projectNameCheck.state = current.includeProjectName ? NSControlStateValueOn : NSControlStateValueOff;

    NSStackView *payloadTop = [NSStackView stackViewWithViews:@[
        awLabel(@"Payload (strict includes workspace title)"), c.modePopup, c.enabledCheck ]];
    payloadTop.spacing = 10;
    NSStackView *payloadChecks = [NSStackView stackViewWithViews:@[
        c.fileCheck, c.projectPathCheck, c.languageCheck, c.filenameCheck, c.projectNameCheck ]];
    payloadChecks.spacing = 12;

    // language overrides table
    c.rows = [NSMutableArray array];
    for (const auto &kv : current.languages)
        [c.rows addObject:[@[ [NSString stringWithUTF8String:kv.first.c_str()] ?: @"",
                              [NSString stringWithUTF8String:kv.second.c_str()] ?: @"" ] mutableCopy]];
    NSTableView *table = [NSTableView new];
    NSTableColumn *extCol = [[NSTableColumn alloc] initWithIdentifier:@"ext"];
    extCol.title = @"Extension";
    extCol.width = 130;
    NSTableColumn *langCol = [[NSTableColumn alloc] initWithIdentifier:@"lang"];
    langCol.title = @"Language name";
    langCol.width = 320;
    [table addTableColumn:extCol];
    [table addTableColumn:langCol];
    table.dataSource = c;
    table.delegate = c;
    table.allowsMultipleSelection = YES;
    table.usesAlternatingRowBackgroundColors = YES;
    c.table = table;
    NSScrollView *scroll = [NSScrollView new];
    scroll.documentView = table;
    scroll.hasVerticalScroller = YES;
    scroll.borderType = NSBezelBorder;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll.heightAnchor constraintGreaterThanOrEqualToConstant:150].active = YES;

    NSTextField *hint = awLabel(
        @"Examples: py → Python, tpl → Template. Empty table uses editor languages.");
    hint.textColor = [NSColor secondaryLabelColor];
    NSButton *add = [NSButton buttonWithTitle:@"Add" target:c action:@selector(addRow:)];
    NSButton *remove = [NSButton buttonWithTitle:@"Remove" target:c action:@selector(removeRows:)];
    NSStackView *tableActions = [NSStackView stackViewWithViews:@[ hint, add, remove ]];
    tableActions.spacing = 8;
    [hint setContentHuggingPriority:NSLayoutPriorityDefaultLow
                     forOrientation:NSLayoutConstraintOrientationHorizontal];

    NSStackView *tableStack = [NSStackView stackViewWithViews:@[ scroll, tableActions ]];
    tableStack.orientation = NSUserInterfaceLayoutOrientationVertical;
    tableStack.alignment = NSLayoutAttributeLeading;
    tableStack.spacing = 8;
    tableStack.translatesAutoresizingMaskIntoConstraints = NO;
    [tableActions.widthAnchor constraintEqualToAnchor:tableStack.widthAnchor].active = YES;
    [scroll.widthAnchor constraintEqualToAnchor:tableStack.widthAnchor].active = YES;

    NSBox *languageBox = [NSBox new];
    languageBox.title = @"Language overrides";
    languageBox.translatesAutoresizingMaskIntoConstraints = NO;
    [languageBox.contentView addSubview:tableStack];
    [NSLayoutConstraint activateConstraints:@[
        [tableStack.leadingAnchor constraintEqualToAnchor:languageBox.contentView.leadingAnchor constant:10],
        [tableStack.topAnchor constraintEqualToAnchor:languageBox.contentView.topAnchor constant:6],
        [tableStack.trailingAnchor constraintEqualToAnchor:languageBox.contentView.trailingAnchor constant:-10],
        [tableStack.bottomAnchor constraintEqualToAnchor:languageBox.contentView.bottomAnchor constant:-8],
    ]];

    // error line + buttons
    c.errorLabel = awLabel(warning ?: @"");
    c.errorLabel.textColor = [NSColor systemRedColor];
    c.errorLabel.lineBreakMode = NSLineBreakByTruncatingTail;
    NSButton *saveBtn = [NSButton buttonWithTitle:@"Save" target:c action:@selector(saveClicked:)];
    saveBtn.keyEquivalent = @"\r";
    NSButton *cancelBtn = [NSButton buttonWithTitle:@"Cancel" target:c action:@selector(cancelClicked:)];
    cancelBtn.keyEquivalent = @"\033";
    NSView *buttonSpacer = [NSView new];
    [buttonSpacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSStackView *buttons = [NSStackView stackViewWithViews:@[ buttonSpacer, cancelBtn, saveBtn ]];
    buttons.spacing = 10;

    NSStackView *root = [NSStackView stackViewWithViews:@[
        heading, subtitle, connectionBox, payloadTop, payloadChecks,
        languageBox, c.errorLabel, buttons ]];
    root.orientation = NSUserInterfaceLayoutOrientationVertical;
    root.alignment = NSLayoutAttributeLeading;
    root.spacing = 12;
    root.translatesAutoresizingMaskIntoConstraints = NO;
    [window.contentView addSubview:root];
    [NSLayoutConstraint activateConstraints:@[
        [root.leadingAnchor constraintEqualToAnchor:window.contentView.leadingAnchor constant:20],
        [root.topAnchor constraintEqualToAnchor:window.contentView.topAnchor constant:20],
        [root.trailingAnchor constraintEqualToAnchor:window.contentView.trailingAnchor constant:-20],
        [root.bottomAnchor constraintEqualToAnchor:window.contentView.bottomAnchor constant:-20],
    ]];
    for (NSView *wide in @[ connectionBox, languageBox, buttons, (NSView *)c.errorLabel ])
        [wide.widthAnchor constraintEqualToAnchor:root.widthAnchor].active = YES;

    [c updateEndpoint];
    [c updatePayloadEnables];
    [table reloadData];

    [window center];
    [NSApp runModalForWindow:window];
    sController = nil;
    sSave = nullptr;
}

#include <dlfcn.h>
// dia-browser-use core: the AgentHost commands. AgentHost (tweak/AgentHost) loads this dylib at run
// time, so a change here needs no Dia relaunch. Build and load it with scripts/build-core.
#include <malloc/malloc.h>
#import <QuartzCore/QuartzCore.h>
#include <mach-o/dyld.h>
#include <mach/mach_vm.h>
#import "StdPatch/StdPatch.h"
#import <objc/runtime.h>
#import <objc/message.h>
#include <os/log.h>
// A lab copy of Dia: bundle id company.thebrowser.dia.lab or .lab2 (a second, separate lab).
static BOOL DPIsLab(void) { NSString *b = NSBundle.mainBundle.bundleIdentifier; return [b hasSuffix:@".lab"] || [b hasSuffix:@".lab2"]; }
// The tab-store commands use Dia 1.63 layouts (closure offsets, struct sizes, enum tags). They refuse other versions.

static NSString *const DPCoreVersionString = @"0.9.0";

typedef void (^DPReplyBlock)(id res, NSString *err);

// Keep in step with DPHostAPI in tweak/AgentHost/AgentHost.m.
typedef struct {
    int version;
    NSMenu *(*captureMenu)(void (^trigger)(void));
} DPHostAPI;

static DPHostAPI DPAPI;

id DPBrowserOfWindow(NSWindow *window);
id DPGroupingDelegate(id browser);    // DiaPatches: the browser's delegate, Dia's Objective-C bridge into its tab store
NSArray *DPTrackedContents(id browser);
long long DPSessionOf(id contents);  // DiaPatches: the ArcBrowser behind a window's current space

// NSPopover show calls go through this hook. It is installed once per process; an old core stays
// loaded after a reload, so the hook's code stays valid.
//  - While dia-browser-use runs an icon command, the picker is hidden before it draws, and an anchor
//    outside the view is moved inside. Dia anchors a nested group's picker at the outer width
//    (x=187 in a 185-wide cell), and NSPopover refuses to show there (measured on Dia 1.63).
//  - A short log helps diagnose pickers that do not open.
static NSMutableArray<NSString *> *DPPopoverLog;
static IMP DPPopoverShowOriginal;
static BOOL DPIconInProgress;
static void DPPopover_show(NSPopover *self, SEL _cmd, NSRect rect, NSView *view, NSRectEdge edge) {
    NSRect b = view.bounds;
    if (DPIconInProgress && !NSContainsRect(b, rect) && NSWidth(b) > 2 && NSHeight(b) > 2) {
        rect.origin.x = MIN(MAX(rect.origin.x, NSMinX(b)), NSMaxX(b) - MAX(NSWidth(rect), 1));
        rect.origin.y = MIN(MAX(rect.origin.y, NSMinY(b)), NSMaxY(b) - MAX(NSHeight(rect), 1));
    }
    if (DPPopoverLog.count > 40) [DPPopoverLog removeObjectsInRange:NSMakeRange(0, 20)];
    [DPPopoverLog addObject:[NSString stringWithFormat:@"show rel %@ rect=%@ bounds=%@ ours=%d", NSStringFromClass(view.class), NSStringFromRect(rect), NSStringFromRect(b), DPIconInProgress]];
    ((void (*)(id, SEL, NSRect, NSView *, NSRectEdge))DPPopoverShowOriginal)(self, _cmd, rect, view, edge);
    if (DPIconInProgress) self.contentViewController.view.window.alphaValue = 0;
    [DPPopoverLog addObject:[NSString stringWithFormat:@"after: shown=%d", self.isShown]];
}
// Each core puts its hook on top when it loads. The hook below it, from an older core or AppKit,
// becomes its original. Older hooks only log and pass the call on, because their flags stay off.
static void DPInstallPopoverHook(void) {
    if (DPPopoverShowOriginal) return;
    static const char key = 0;
    DPPopoverLog = objc_getAssociatedObject(NSPopover.class, &key) ?: [NSMutableArray array];
    objc_setAssociatedObject(NSPopover.class, &key, DPPopoverLog, OBJC_ASSOCIATION_RETAIN);
    Method m = class_getInstanceMethod(NSPopover.class, @selector(showRelativeToRect:ofView:preferredEdge:));
    DPPopoverShowOriginal = method_setImplementation(m, (IMP)DPPopover_show);
}

#pragma mark - The agent window: a Dia window the user never sees

static void DPPoll(double seconds, BOOL (^check)(void), void (^done)(BOOL ok));

// While DPHidingNewWindow is set, a Dia window that Dia tries to show goes to the back, fully
// transparent and deaf to the mouse, and Dia may not activate itself. The window is still a real
// Dia window, so it has its own space and selection and keeps pages loaded.
static BOOL DPHidingNewWindow;
static IMP DPOrigMakeKey, DPOrigOrderFront, DPOrigOrderFrontRegardless, DPOrigActivate, DPOrigActivateIgnoring, DPOrigMakeKeyWindow;
// Selectors are unique per process, so this key stays the same across core reloads.
#define DPAgentWindowKey ((const void *)sel_registerName("diaBrowserUseAgentWindow"))

// Dia restores the agent window at relaunch as a plain window with the same identifier,
// so the core keeps that identifier in a file and hides any window that has it.
static NSString *DPAgentIDPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/dia-browser-use/agent-window.txt"];
}
static NSString *DPSavedAgentID(void) {
    static NSString *cached;
    static BOOL read;
    if (!read) { read = YES; cached = [[NSString stringWithContentsOfFile:DPAgentIDPath() encoding:NSUTF8StringEncoding error:nil] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet]; }
    return cached.length ? cached : nil;
}
static void DPSaveAgentID(NSString *ident) {
    if (ident.length) [ident writeToFile:DPAgentIDPath() atomically:YES encoding:NSUTF8StringEncoding error:nil];
    else [NSFileManager.defaultManager removeItemAtPath:DPAgentIDPath() error:nil];
}

// Test-lab only: every window of the lab Dia stays hidden, and the lab Dia never activates.
static BOOL DPLabQuiet;

static NSWindow *DPAgentWindow(void) {
    NSWindow *w = objc_getAssociatedObject(NSApp, DPAgentWindowKey);
    if (w) return w;
    NSString *saved = DPSavedAgentID();
    if (saved) for (NSWindow *x in NSApp.windows)
        if ([x.identifier isEqual:saved]) { objc_setAssociatedObject(NSApp, DPAgentWindowKey, x, OBJC_ASSOCIATION_RETAIN); return x; }
    // Made by an older core: the only Dia window that is hidden this way. The lab hides every window, so skip it there.
    if (!DPLabQuiet) for (NSWindow *x in NSApp.windows)
        if (DPIsKind(x, DPDiaWindow) && x.isVisible && x.alphaValue == 0 && x.ignoresMouseEvents) {
            objc_setAssociatedObject(NSApp, DPAgentWindowKey, x, OBJC_ASSOCIATION_RETAIN);
            return x;
        }
    return nil;
}
static BOOL DPIsAgentWindow(NSWindow *w) { return w && w == DPAgentWindow(); }
// Windows that existed when the agent window was asked for. Only a window outside this set is new.
static NSHashTable<NSWindow *> *DPKnownWindows;
// While an agent action runs, Dia may not bring any window forward or activate itself.
static BOOL DPAgentAction;
static BOOL DPShouldHide(NSWindow *w) {
    return DPIsAgentWindow(w) || (DPLabQuiet && DPIsKind(w, DPDiaWindow)) || (DPHidingNewWindow && DPIsKind(w, DPDiaWindow) && ![DPKnownWindows containsObject:w]);
}
static BOOL DPShouldBlock(NSWindow *w) { return (DPAgentAction || DPHidingNewWindow) && !DPShouldHide(w); }

static void DPHide(NSWindow *w) {
    w.alphaValue = 0;
    w.ignoresMouseEvents = YES;
    w.excludedFromWindowsMenu = YES;
    [w orderBack:nil];
}

static void DPW_makeKeyAndOrderFront(NSWindow *self, SEL _cmd, id sender) {
    if (DPShouldHide(self)) return DPHide(self);
    if (DPShouldBlock(self)) return;
    ((void (*)(id, SEL, id))DPOrigMakeKey)(self, _cmd, sender);
}
static void DPW_orderFront(NSWindow *self, SEL _cmd, id sender) {
    if (DPShouldHide(self)) return DPHide(self);
    if (DPShouldBlock(self)) return;
    ((void (*)(id, SEL, id))DPOrigOrderFront)(self, _cmd, sender);
}
static void DPW_orderFrontRegardless(NSWindow *self, SEL _cmd) {
    if (DPShouldHide(self)) return DPHide(self);
    if (DPShouldBlock(self)) return;
    ((void (*)(id, SEL))DPOrigOrderFrontRegardless)(self, _cmd);
}
static void DPW_makeKeyWindow(NSWindow *self, SEL _cmd) {
    if (DPShouldHide(self) || DPShouldBlock(self)) return;
    ((void (*)(id, SEL))DPOrigMakeKeyWindow)(self, _cmd);
}
static void DPA_activate(NSApplication *self, SEL _cmd) {
    if (DPHidingNewWindow || DPAgentAction || DPLabQuiet) return;
    ((void (*)(id, SEL))DPOrigActivate)(self, _cmd);
}
static void DPA_activateIgnoring(NSApplication *self, SEL _cmd, BOOL flag) {
    if (DPHidingNewWindow || DPAgentAction || DPLabQuiet) return;
    ((void (*)(id, SEL, BOOL))DPOrigActivateIgnoring)(self, _cmd, flag);
}

static void DPSwap(Class c, SEL sel, IMP imp, IMP *orig) {
    Method m = class_getInstanceMethod(c, sel);
    if (m) *orig = method_setImplementation(m, imp);
}

static void DPInstallWindowHooks(void) {
    if (DPOrigMakeKey) return;
    DPSwap(NSWindow.class, @selector(makeKeyAndOrderFront:), (IMP)DPW_makeKeyAndOrderFront, &DPOrigMakeKey);
    DPSwap(NSWindow.class, @selector(orderFront:), (IMP)DPW_orderFront, &DPOrigOrderFront);
    DPSwap(NSWindow.class, @selector(orderFrontRegardless), (IMP)DPW_orderFrontRegardless, &DPOrigOrderFrontRegardless);
    DPSwap(NSWindow.class, @selector(makeKeyWindow), (IMP)DPW_makeKeyWindow, &DPOrigMakeKeyWindow);
    DPSwap(NSApplication.class, @selector(activate), (IMP)DPA_activate, &DPOrigActivate);
    DPSwap(NSApplication.class, @selector(activateIgnoringOtherApps:), (IMP)DPA_activateIgnoring, &DPOrigActivateIgnoring);
}

static NSMenuItem *DPMainMenuItem(NSString *menuTitle, NSString *itemTitle) {
    NSMenu *menu = [NSApp.mainMenu itemWithTitle:menuTitle].submenu;
    if ([menu.delegate respondsToSelector:@selector(menuNeedsUpdate:)]) [menu.delegate menuNeedsUpdate:menu];
    [menu update];
    return [menu itemWithTitle:itemTitle];
}

// Makes the agent window once, and returns it. Dia's own "New Window" makes it; the hooks keep it unseen.
static void DPEnsureAgentWindow(void (^done)(NSWindow *w, NSString *err)) {
    NSWindow *existing = DPAgentWindow();
    if (existing && existing.isVisible) {
        if (!DPSavedAgentID()) DPSaveAgentID(existing.identifier);
        return done(existing, nil);
    }
    NSMenuItem *item = DPMainMenuItem(@"File", @"New Window");
    if (!item.enabled) return done(nil, @"File > New Window is not available");
    NSSet *before = [NSSet setWithArray:NSApp.windows];
    DPKnownWindows = [NSHashTable weakObjectsHashTable];
    for (NSWindow *w in before) [DPKnownWindows addObject:w];
    NSWindow *userKey = NSApp.keyWindow;
    DPHidingNewWindow = YES;
    [item.menu performActionForItemAtIndex:[item.menu indexOfItem:item]];
    DPPoll(3.0, ^BOOL {
        for (NSWindow *w in NSApp.windows)
            if (![before containsObject:w] && DPIsKind(w, DPDiaWindow)) { objc_setAssociatedObject(NSApp, DPAgentWindowKey, w, OBJC_ASSOCIATION_RETAIN); DPHide(w); return YES; }
        return NO;
    }, ^(BOOL made) {
        // Keep hiding a little longer: Dia may show the window again after its first layout.
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            DPHidingNewWindow = NO;
            if (userKey && userKey.isVisible && !userKey.isKeyWindow && NSApp.isActive) [userKey makeKeyWindow];
            NSWindow *w = DPAgentWindow();
            if (w) { DPHide(w); DPSaveAgentID(w.identifier); }
            done(made ? w : nil, made ? nil : @"Dia made no new window");
        });
    });
}

// Dia runs with --enable-applescript-javascript so that dia-browser-use can use Dia's own "execute".
// That flag would let any app with Automation access run JavaScript in the user's tabs, so only
// in-process calls (no Apple event) may execute. Outside callers get an error.
static IMP DPOrigExecJS;
static id DPExecJSGate(id self, SEL _cmd, NSScriptCommand *command) {
    if (![command isKindOfClass:NSScriptCommand.class] || command.appleEvent) {
        if ([command isKindOfClass:NSScriptCommand.class]) {
            command.scriptErrorNumber = -10006;
            command.scriptErrorString = @"dia-browser-use blocks JavaScript from other apps.";
        }
        return nil;
    }
    return ((id (*)(id, SEL, id))DPOrigExecJS)(self, _cmd, command);
}
static void DPInstallExecGate(void) {
    if (DPOrigExecJS) return;
    Method m = class_getInstanceMethod(objc_getClass("DiaAppleScriptTab"), sel_registerName("executeJavascript:"));
    if (m) DPOrigExecJS = method_setImplementation(m, (IMP)DPExecJSGate);
}

static void DPInstallAgentLogos(void);
__attribute__((visibility("default"))) NSString *DPCoreInit(const DPHostAPI *api) {
    DPAPI = *api;
    dispatch_async(dispatch_get_main_queue(), ^{ DPInstallAgentLogos(); });
    DPInstallPopoverHook();
    DPInstallWindowHooks();
    DPInstallExecGate();
    // The lab Dia stays hidden from the moment the core loads, before any command arrives.
    if (DPIsLab()) {
        DPLabQuiet = YES;
        for (NSWindow *w in NSApp.windows) if (DPIsKind(w, DPDiaWindow)) DPHide(w);
    }
    // A restored agent window: hide it now. Close it before Dia quits, so Dia does not restore it.
    NSWindow *agent = DPAgentWindow();
    if (agent && agent.alphaValue != 0) DPHide(agent);
    static id quitObserver;
    if (!quitObserver) quitObserver = [NSNotificationCenter.defaultCenter addObserverForName:NSApplicationWillTerminateNotification object:nil queue:nil usingBlock:^(NSNotification *n) {
        NSWindow *w = DPAgentWindow();
        if (w) [w close];
    }];
    return DPCoreVersionString;
}

static NSWindow *DPWindowWithID(NSString *ident) {
    for (NSWindow *w in NSApp.windows) if ([w.identifier isEqual:ident]) return w;
    return nil;
}

static void DPAfter(double seconds, dispatch_block_t block) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(seconds * NSEC_PER_SEC)), dispatch_get_main_queue(), block);
}

static void DPFocusScript(id obj) {
    @try { ((void (*)(id, SEL, id))objc_msgSend)(obj, @selector(focus:), nil); } @catch (NSException *e) {}
}

// Calls done once the scripting window's active tab is tabID, or after `tries` checks 0.2 s apart.
// It reads a fresh scripting window each time: one scripting object keeps the values it had when it was made.
static void DPWhenShown(NSString *windowID, NSString *tabID, int tries, void (^done)(BOOL, NSString *)) {
    id sw = nil;
    for (id x in [NSApp valueForKey:@"appleScriptWindows"]) if ([[x valueForKey:@"windowId"] isEqual:windowID]) sw = x;
    BOOL shown = [[[sw valueForKey:@"activeTab"] valueForKey:@"tabId"] isEqual:tabID];
    if (shown || tries <= 0) { done(shown, [[sw valueForKey:@"activeProfile"] valueForKey:@"name"] ?: @""); return; }
    DPAfter(0.2, ^{ DPWhenShown(windowID, tabID, tries - 1, done); });
}

// The scripting window, space and tab for a Dia tab id, in the user's windows only.
static BOOL DPFindScriptTab(NSString *tabID, id *outWindow, id *outProfile, id *outTab) {
    NSWindow *agent = DPAgentWindow();
    for (id sw in [NSApp valueForKey:@"appleScriptWindows"]) {
        if (agent && [agent.identifier isEqual:[sw valueForKey:@"windowId"]]) continue;
        for (id p in [sw valueForKey:@"appleScriptProfiles"])
            for (id t in [p valueForKey:@"appleScriptTabs"])
                if ([[t valueForKey:@"tabId"] isEqual:tabID]) { *outWindow = sw; *outProfile = p; *outTab = t; return YES; }
    }
    return NO;
}

static void DPRestoreFocus(NSWindow *window, NSResponder *responder);


#pragma mark - Trace: which ArcBrowser calls make a tab's page

static NSMutableArray *DPTraceLog;
static IMP DPTraceOrig[8];
static const char *DPTraceSels[] = { "createWebContents:", "takeOwnershipOfWebContents:", "canRestoreWebContentsWithSessionId:", "restoreWebContentsWithSessionId:", "restoreForeignTab:" };
static void DPTraceNote(int i, id self, id arg, id result) {
    if (!DPTraceLog) return;
    NSArray *stack = [NSThread callStackReturnAddresses];
    NSMutableArray *frames = [NSMutableArray array];
    for (NSUInteger k = 1; k < MIN(stack.count, (NSUInteger)48); k++) {
        Dl_info info; uintptr_t a = [stack[k] unsignedLongValue];
        if (dladdr((void *)a, &info)) [frames addObject:[NSString stringWithFormat:@"%s+0x%lx %s", strrchr(info.dli_fname, '/') + 1, a - (uintptr_t)info.dli_fbase, info.dli_sname ?: ""]];
    }
    id sid = [self respondsToSelector:@selector(sessionId)] ? [[self valueForKey:@"sessionId"] valueForKey:@"identifier"] : nil;
    [DPTraceLog addObject:@{ @"sel": @(DPTraceSels[i]), @"browser": sid ?: NSNull.null,
                             @"argClass": arg ? NSStringFromClass([arg class]) : @"nil", @"arg": [arg description] ?: @"",
                             @"result": result ? [NSString stringWithFormat:@"%@ %@", NSStringFromClass([result class]), result] : @"nil", @"stack": frames }];
}
#define DPTRACE(i) static id DPTrace##i(id self, SEL _cmd, id arg) { id r = ((id (*)(id, SEL, id))DPTraceOrig[i])(self, _cmd, arg); DPTraceNote(i, self, arg, r); return r; }
DPTRACE(0) DPTRACE(1) DPTRACE(3) DPTRACE(4)
static BOOL DPTrace2(id self, SEL _cmd, id arg) { BOOL r = ((BOOL (*)(id, SEL, id))DPTraceOrig[2])(self, _cmd, arg); DPTraceNote(2, self, arg, @(r)); return r; }
static IMP DPTraceOrigCreate, DPTraceOrigRestore;
static id DPTraceSID(id o) { return [o respondsToSelector:@selector(sessionId)] ? ([[o valueForKey:@"sessionId"] valueForKey:@"identifier"] ?: NSNull.null) : NSNull.null; }
static void DPTraceDidCreate(id self, SEL _cmd, id b, id wc, BOOL active) {
    if (DPTraceLog) [DPTraceLog addObject:@{ @"sel": @"delegate didCreateNewWebContents", @"browser": DPTraceSID(b), @"arg": [NSString stringWithFormat:@"%@ active=%d", DPTraceSID(wc), active], @"argClass": @"", @"result": @"", @"stack": @[] }];
    ((void (*)(id, SEL, id, id, BOOL))DPTraceOrigCreate)(self, _cmd, b, wc, active);
}
static void DPTraceDidRestore(id self, SEL _cmd, id b, id wc, id sid) {
    if (DPTraceLog) [DPTraceLog addObject:@{ @"sel": @"delegate didRestoreWebContents", @"browser": DPTraceSID(b), @"arg": [NSString stringWithFormat:@"%@ sid=%@", DPTraceSID(wc), sid], @"argClass": @"", @"result": @"", @"stack": @[] }];
    ((void (*)(id, SEL, id, id, id))DPTraceOrigRestore)(self, _cmd, b, wc, sid);
}
static void DPTraceInstall(void) {
    static BOOL done; if (done) return; done = YES;
    Class dc = objc_getClass("ADK.ChromiumBrowser");
    Method m1 = class_getInstanceMethod(dc, sel_registerName("browser:didCreateNewWebContents:isActive:"));
    if (m1) DPTraceOrigCreate = method_setImplementation(m1, (IMP)DPTraceDidCreate);
    Method m2 = class_getInstanceMethod(dc, sel_registerName("browser:didRestoreWebContents:withSessionId:"));
    if (m2) DPTraceOrigRestore = method_setImplementation(m2, (IMP)DPTraceDidRestore);
    IMP imps[] = { (IMP)DPTrace0, (IMP)DPTrace1, (IMP)DPTrace2, (IMP)DPTrace3, (IMP)DPTrace4 };
    Class c = objc_getClass("ArcBrowser");
    for (int i = 0; i < 5; i++) { Method m = class_getInstanceMethod(c, sel_registerName(DPTraceSels[i])); if (m) DPTraceOrig[i] = method_setImplementation(m, imps[i]); }
}

#pragma mark - Sidebar lookup

static NSString *DPRowTitle(NSView *tab) {
    NSString *title = tab.accessibilityTitle;
    return [title isKindOfClass:NSString.class] ? title : nil;
}

static void DPCollectTabs(NSView *root, Class kind, NSMutableArray<NSView *> *out) {
    if (!root) return;
    if ([root isKindOfClass:kind]) [out addObject:root];
    for (NSView *sub in root.subviews) DPCollectTabs(sub, kind, out);
}

static NSArray<NSView *> *DPAllTabRows(void) {
    Class kind = objc_getClass(DPDiaTabView);
    NSMutableArray *rows = [NSMutableArray array];
    if (!kind) return rows;
    for (NSWindow *window in NSApp.windows) {
        if (!window.isVisible || !DPIsKind(window, DPDiaWindow)) continue;
        DPCollectTabs(window.contentView, kind, rows);
    }
    return rows;
}

// The request's depth, when given, picks between rows with the same title.
static NSInteger DPWantDepth = -1;
static NSInteger DPGroupDepth(NSView *row);

// The one sidebar row with this title. More than one match is an error: a wrong row can close the
// user's tab (measured: "Close" on a duplicate "New Tab" title closed the user's start page).
static NSView *DPTabRowByID(NSString *tabID, NSString **error);
static NSView *DPTabRowChecked(NSString *title, NSString **error) {
    if ([title hasPrefix:@"id:"]) return DPTabRowByID([title substringFromIndex:3], error);
    NSMutableArray<NSView *> *hits = [NSMutableArray array];
    for (NSView *row in DPAllTabRows())
        if ([DPRowTitle(row) isEqualToString:title] && (DPWantDepth < 0 || DPGroupDepth(row) == DPWantDepth)) [hits addObject:row];
    if (hits.count == 1) return hits.firstObject;
    if (error) *error = hits.count ? [NSString stringWithFormat:@"%lu sidebar rows match that title; pass depth", (unsigned long)hits.count]
                                   : [NSString stringWithFormat:@"no sidebar tab titled \"%@\"", title];
    return nil;
}

static NSView *DPTabRow(NSString *title) { return DPTabRowChecked(title, NULL); }

// A tab given as "id:<Dia tab id>" is found by Dia's own tab id, not by its title.
static NSString *DPRowTabID(NSView *tab);
static NSView *DPTabRowByID(NSString *tabID, NSString **error) {
    NSMutableArray<NSView *> *hits = [NSMutableArray array];
    for (NSView *row in DPAllTabRows()) if ([DPRowTabID(row) isEqualToString:tabID]) [hits addObject:row];
    if (hits.count == 1) return hits.firstObject;
    if (error) *error = hits.count ? [NSString stringWithFormat:@"%lu sidebar rows show tab %@", (unsigned long)hits.count, tabID]
                                   : [NSString stringWithFormat:@"no sidebar row on screen shows tab %@", tabID];
    return nil;
}

// Dia's own id for the tab a sidebar row shows: the tabID of its TabContentController. This is the
// same id the scripting model gives (the "id" of a tab in any space).
static NSString *DPRowTabID(NSView *tab) {
    NSMutableArray *contentViews = [NSMutableArray array];
    id views = DPSwiftValue(tab, @"contentViews");
    if ([views isKindOfClass:NSDictionary.class]) [contentViews addObjectsFromArray:[views allValues]];
    id coalesced = DPSwiftValue(tab, @"coalescedContentView");
    if (coalesced) [contentViews addObject:coalesced];
    for (id cv in contentViews) {
        id ctrl = DPSwiftValue(DPSwiftValue(cv, @"viewModel"), @"delegate");
        id panes = DPSwiftValue(ctrl, @"paneControllers");
        NSArray *entries = [panes isKindOfClass:NSDictionary.class] ? [panes allValues] : ctrl ? @[ ctrl ] : @[];
        for (id e in entries) {
            id c = DPSwiftValue(e, @"controller") ?: e;
            id tid = DPSwiftValue(c, @"tabID");
            NSString *s = [tid description];
            NSRange r = [s rangeOfString:@"[0-9A-F]{8}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{4}-[0-9A-F]{12}" options:NSRegularExpressionSearch];
            if (r.location != NSNotFound) return [s substringWithRange:r];
        }
    }
    return nil;
}

static NSArray<NSView *> *DPRowsInWindow(NSWindow *window) {
    Class kind = objc_getClass(DPDiaTabView);
    NSMutableArray *rows = [NSMutableArray array];
    if (kind && window.contentView) DPCollectTabs(window.contentView, kind, rows);
    return rows;
}

// The innermost group around a tab row, and that group's header view.
static BOOL DPIsGroup(NSView *view) { return DPIsKind(view, DPDiaTabGroupView) || DPIsKind(view, DPDiaTabGroupCell); }

static NSView *DPCollectionOf(NSView *view) {
    for (NSView *v = view.superview; v; v = v.superview)
        if ([v isKindOfClass:NSCollectionView.class]) return v;
    return nil;
}

// Dia 1.63 draws the sidebar as one flat collection view. An open group is one tall cell, and its
// tabs are separate cells laid over it. So the groups around a tab are the group cells whose frame
// holds the tab's center, innermost (shortest) first. Older Dia nests the views, so walk up as well.
static NSArray<NSView *> *DPGroupsAround(NSView *row) {
    NSMutableArray<NSView *> *groups = [NSMutableArray array];
    for (NSView *view = row.superview; view; view = view.superview)
        if (DPIsGroup(view)) [groups addObject:view];
    NSView *cv = DPCollectionOf(row);
    if (!cv) return groups;
    NSRect r = [row convertRect:row.bounds toView:cv];
    NSPoint mid = NSMakePoint(NSMidX(r), NSMidY(r));
    NSMutableArray<NSView *> *cells = [NSMutableArray array];
    for (NSView *g in DPFindViews(DPDiaTabGroupCell)) {
        if (g.window != row.window || DPCollectionOf(g) != cv || g.isHiddenOrHasHiddenAncestor || [groups containsObject:g]) continue;
        NSRect gr = [g convertRect:g.bounds toView:cv];
        if (NSPointInRect(mid, gr) && NSHeight(gr) > NSHeight(r) + 1) [cells addObject:g];
    }
    [cells sortUsingComparator:^NSComparisonResult(NSView *a, NSView *b) {
        return [@(NSHeight(a.frame)) compare:@(NSHeight(b.frame))];
    }];
    [groups addObjectsFromArray:cells];
    return groups;
}

static NSView *DPGroupViewOf(NSView *row) { return DPGroupsAround(row).firstObject; }

static NSView *DPFindHeader(NSView *root) {
    if (DPIsKind(root, DPDiaTabGroupHeader)) return root;
    for (NSView *sub in root.subviews) {
        if (DPIsKind(sub, DPDiaTabGroupView)) continue;  // a nested group's header is not ours
        NSView *found = DPFindHeader(sub);
        if (found) return found;
    }
    return nil;
}

static NSInteger DPGroupDepth(NSView *row) { return (NSInteger)DPGroupsAround(row).count; }

#pragma mark - Menus without showing them

static NSMenu *DPMenuOfView(NSView *view) {
    NSPoint point = [view convertPoint:NSMakePoint(NSMidX(view.bounds), NSMidY(view.bounds)) toView:nil];
    NSEvent *click = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:point modifierFlags:0
                                       timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:view.window.windowNumber
                                         context:nil eventNumber:0 clickCount:1 pressure:1];
    NSMenu *menu = [view menuForEvent:click];
    if (menu.delegate && [menu.delegate respondsToSelector:@selector(menuNeedsUpdate:)]) [menu.delegate menuNeedsUpdate:menu];
    [menu update];
    return menu;
}

// Dia 1.63 builds a group's menu in rightMouseDown: and pops it up at once. The host catches it, so
// nothing shows. The click point is the group's header line: the top of the cell.
// Only for group cells. A tab row's rightMouseDown: goes through NSView's own path, which shows a
// real menu and waits in a tracking loop (measured on Dia 1.63).
static NSMenu *DPCaughtMenu(NSView *cell, BOOL headerLine) {
    if (!DPIsKind(cell, DPDiaTabGroupCell)) return nil;
    NSRect b = cell.bounds;
    CGFloat y = !headerLine ? NSMidY(b) : cell.isFlipped ? NSMinY(b) + 14 : NSMaxY(b) - 14;
    NSPoint point = [cell convertPoint:NSMakePoint(NSMinX(b) + 40, y) toView:nil];
    NSEvent *click = [NSEvent mouseEventWithType:NSEventTypeRightMouseDown location:point modifierFlags:0
                                       timestamp:NSProcessInfo.processInfo.systemUptime windowNumber:cell.window.windowNumber
                                         context:nil eventNumber:0 clickCount:1 pressure:1];
    NSMenu *menu = DPAPI.captureMenu(^{ [cell rightMouseDown:click]; });
    if (menu.delegate && [menu.delegate respondsToSelector:@selector(menuNeedsUpdate:)]) [menu.delegate menuNeedsUpdate:menu];
    [menu update];
    return menu;
}

static NSMenu *DPMenuFor(NSString *kind, NSString *tabTitle, NSString **error) {
    NSView *row = DPTabRowChecked(tabTitle, error);
    if (!row) return nil;
    if ([kind isEqualToString:@"tab"]) {
        NSMenu *menu = DPMenuOfView(row);
        if (!menu) *error = @"tab has no menu";
        return menu;
    }
    NSView *group = DPGroupViewOf(row);
    if (!group) { *error = @"tab is not in a group"; return nil; }
    if (DPIsKind(group, DPDiaTabGroupCell)) {
        NSMenu *menu = DPCaughtMenu(group, YES);
        if (!menu) *error = @"group cell gave no menu";
        return menu;
    }
    NSView *header = DPFindHeader(group);
    if (!header) { *error = @"group header not found"; return nil; }
    NSMenu *menu = DPMenuOfView(header);
    if (!menu) *error = @"group header has no menu";
    return menu;
}

static void DPListItems(NSMenu *menu, NSString *prefix, NSMutableArray *out) {
    for (NSMenuItem *item in menu.itemArray) {
        if (item.isSeparatorItem || item.hidden) continue;
        NSString *title = item.title.length ? item.title : (item.accessibilityLabel ?: @"");
        NSString *path = prefix.length ? [NSString stringWithFormat:@"%@ > %@", prefix, title] : title;
        [out addObject:@{ @"title": path, @"enabled": @(item.enabled) }];
        if (item.submenu) DPListItems(item.submenu, path, out);
    }
}

static NSMenuItem *DPFindItem(NSMenu *menu, NSArray<NSString *> *titles) {
    for (NSMenuItem *item in menu.itemArray) {
        if (item.hidden) continue;
        if ([titles containsObject:item.title] && item.enabled) return item;
        NSMenuItem *found = item.submenu ? DPFindItem(item.submenu, titles) : nil;
        if (found) return found;
    }
    return nil;
}

#pragma mark - Focus: the user's text cursor goes back where it was

typedef struct { __unsafe_unretained NSWindow *window; __unsafe_unretained NSResponder *responder; } DPFocus;

static NSWindow *DPSidebarWindow(NSString *tabTitle) {
    NSView *row = tabTitle ? DPTabRow(tabTitle) : nil;
    return row.window ?: NSApp.keyWindow;
}

static void DPRestoreFocus(NSWindow *window, NSResponder *responder) {
    if (!window || !responder) return;
    for (NSNumber *delay in @[ @0.0, @0.2, @0.6, @1.2 ]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (window.firstResponder != responder) [window makeFirstResponder:responder];
        });
    }
}

// A caught menu never opened, so tell its owner it closed, as AppKit would after a real menu.
static void DPEndTracking(NSMenu *menu) {
    for (NSMenu *m = menu; m; m = m.supermenu) {
        if ([m.delegate respondsToSelector:@selector(menuDidClose:)]) [m.delegate menuDidClose:m];
        [NSNotificationCenter.defaultCenter postNotificationName:NSMenuDidEndTrackingNotification object:m];
    }
}

static void DPRunItem(NSMenuItem *item) {
    NSMenu *menu = item.menu;
    if (!menu) { os_log(OS_LOG_DEFAULT, "dia-browser-use core: menu item has no menu"); return; }
    [menu performActionForItemAtIndex:[menu indexOfItem:item]];
    DPEndTracking(menu);
}

// Calls `check` on the main queue every 40 ms until it returns YES or the time runs out.
static void DPPoll(double seconds, BOOL (^check)(void), void (^done)(BOOL ok)) {
    if (check()) { done(YES); return; }
    if (seconds <= 0) { done(NO); return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.04 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ DPPoll(seconds - 0.04, check, done); });
}

#pragma mark - Accessibility inside Dia (no system AX calls, so no window comes forward)

static NSString *DPAXLabel(id el) {
    NSString *label = nil;
    if ([el respondsToSelector:@selector(accessibilityLabel)]) label = [el accessibilityLabel];
    if (!label.length && [el respondsToSelector:@selector(accessibilityTitle)]) label = [el accessibilityTitle];
    return label ?: @"";
}

static NSString *DPAXRole(id el) { return [el respondsToSelector:@selector(accessibilityRole)] ? ([el accessibilityRole] ?: @"") : @""; }

static void DPAXWalk(id el, int depth, BOOL (^visit)(id el)) {
    if (!el || depth > 30) return;
    if (visit(el)) return;
    NSArray *kids = [el respondsToSelector:@selector(accessibilityChildren)] ? [el accessibilityChildren] : nil;
    for (id kid in kids) DPAXWalk(kid, depth + 1, visit);
}

static id DPAXFind(id root, BOOL (^match)(id el)) {
    __block id found = nil;
    DPAXWalk(root, 0, ^BOOL(id el) { if (found) return YES; if (match(el)) { found = el; return YES; } return NO; });
    return found;
}

static NSWindow *DPVisiblePopover(void) {
    for (NSWindow *w in NSApp.windows)
        if (w.isVisible && [NSStringFromClass(w.class) containsString:@"Popover"]) return w;
    return nil;
}

#pragma mark - Commands


// A menu item holds its menu weakly. Keep the last menu alive, or item.menu is nil and a run does nothing.
static NSMenu *DPHeldMenu;

static NSMenuItem *DPItemFor(NSString *kind, NSString *tab, NSString *titles, NSString **error) {
    NSMenu *menu = DPMenuFor(kind, tab, error);
    DPHeldMenu = menu;
    if (!menu) return nil;
    NSMenuItem *item = DPFindItem(menu, [titles componentsSeparatedByString:@"|"]);
    if (!item) *error = [NSString stringWithFormat:@"no enabled menu item \"%@\"", titles];
    return item;
}

// A nested agent group around one tab: Dia's own "New Group with Tab", then the rename box is closed at once.
static void DPNest(NSString *tab, DPReplyBlock reply) {
    NSString *error = nil;
    NSMenuItem *item = DPItemFor(@"tab", tab, @"New Group with Tab", &error);
    if (!item) return reply(nil, error);
    NSWindow *window = DPSidebarWindow(tab);
    NSResponder *before = window.firstResponder;
    DPRunItem(item);
    DPPoll(1.5, ^BOOL {
        NSResponder *r = window.firstResponder;
        return r != before && [r isKindOfClass:NSTextView.class] && ((NSTextView *)r).isFieldEditor;
    }, ^(BOOL renaming) {
        if (renaming) [(NSTextView *)window.firstResponder insertNewline:nil];
        DPRestoreFocus(window, before);
        reply(@{ @"nested": @YES, @"closedRename": @(renaming) }, nil);
    });
}

// SwiftUI builds the accessibility elements of an NSHostingView only when its accessibilityEnabled
// flag is on. The flag stays off until an outside accessibility client, such as VoiceOver or an
// AX tool, asks the app. In a fresh Dia the icon picker therefore has no buttons to find
// (measured 2026-12-24: AXPopover > AXGroup and nothing more). The core turns the flag on for the
// picker's own hosting views only. The property is Swift, so the core calls its setter by symbol.
typedef void (*DPSwiftBoolSetter)(bool value, void *view __attribute__((swift_context))) __attribute__((swiftcall));
static void DPEnableHostingAX(NSView *view, int depth) {
    static DPSwiftBoolSetter set;
    if (!set) set = (DPSwiftBoolSetter)dlsym(RTLD_DEFAULT, "$s7SwiftUI13NSHostingViewC20accessibilityEnabledSbvsTj");
    if (!set || !view || depth > 16) return;
    for (Class c = view.class; c; c = class_getSuperclass(c))
        if (strstr(class_getName(c), "NSHostingView")) { set(true, (__bridge void *)view); break; }
    for (NSView *kid in view.subviews) DPEnableHostingAX(kid, depth + 1);
}

static BOOL DPAXIsButton(id el, NSString *label) {
    return [DPAXRole(el) isEqualToString:NSAccessibilityButtonRole] && (!label || [DPAXLabel(el) isEqualToString:label]);
}

// Opens the icon picker of the group that holds `tab`, hidden, and gives it to `body` with a block that
// closes it and replies. The picker is never visible and the window keeps its first responder.
static void DPWithIconPicker(NSString *tab, DPReplyBlock reply, void (^body)(NSWindow *picker, DPReplyBlock close)) {
    NSString *error = nil;
    NSMenuItem *item = DPItemFor(@"group", tab, @"Add Icon…|Change Icon…", &error);
    if (!item) return reply(nil, error);
    NSWindow *window = DPSidebarWindow(tab);
    NSResponder *before = window.firstResponder;
    DPIconInProgress = YES;
    DPRunItem(item);
    __block NSWindow *picker = nil;
    DPPoll(1.5, ^BOOL { picker = DPVisiblePopover(); if (picker) picker.alphaValue = 0; return picker != nil; }, ^(BOOL opened) {
        if (!opened) { DPIconInProgress = NO; DPRestoreFocus(window, before); return reply(nil, @"the icon picker did not open"); }
        DPEnableHostingAX(picker.contentView.superview ?: picker.contentView, 0);
        body(picker, ^(id result, NSString *err) {
            DPIconInProgress = NO;
            id pop = DPAXFind(picker, ^BOOL(id el) { return [DPAXRole(el) isEqualToString:NSAccessibilityPopoverRole]; });
            if (!(pop && [pop respondsToSelector:@selector(accessibilityPerformCancel)] && [pop accessibilityPerformCancel])) [picker orderOut:nil];
            DPRestoreFocus(window, before);
            reply(result, err);
        });
    });
}

// Presses the picker's "Icon" tab, so its buttons are the named icons and not the emoji.
static void DPShowIconTab(NSWindow *picker) {
    id tabRadio = DPAXFind(picker, ^BOOL(id el) { return [DPAXRole(el) isEqualToString:NSAccessibilityRadioButtonRole] && [DPAXLabel(el) isEqualToString:@"Icon"]; });
    if (tabRadio) [tabRadio accessibilityPerformPress];
}

// Sets or clears the icon of the group that holds `tab`. The picker opens hidden, gets one press, and closes.
static void DPIcon(NSString *tab, NSString *icon, BOOL clear, DPReplyBlock reply) {
    DPWithIconPicker(tab, reply, ^(NSWindow *picker, DPReplyBlock close) {
        if (clear) {
            __block id trash = nil;
            return DPPoll(1.0, ^BOOL { trash = DPAXFind(picker, ^BOOL(id el) { return DPAXIsButton(el, @""); }); return trash != nil; }, ^(BOOL found) {
                if (!found) return close(nil, @"no clear button: the group has no icon");
                [trash accessibilityPerformPress];
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ close(@{ @"icon": @"cleared" }, nil); });
            });
        }
        DPShowIconTab(picker);
        __block id button = nil;
        DPPoll(1.0, ^BOOL { button = DPAXFind(picker, ^BOOL(id el) { return DPAXIsButton(el, icon); }); return button != nil; }, ^(BOOL found) {
            if (!found) return close(nil, [NSString stringWithFormat:@"no icon named %@", icon]);
            [button accessibilityPerformPress];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ close(@{ @"icon": icon }, nil); });
        });
    });
}

// Lists the names of the icons in the picker's "Icon" tab. The picker opens hidden and closes with no change.
static void DPIconNames(NSString *tab, DPReplyBlock reply) {
    DPWithIconPicker(tab, reply, ^(NSWindow *picker, DPReplyBlock close) {
        DPShowIconTab(picker);
        __block NSArray *names = @[];
        __block NSUInteger lastCount = NSNotFound;
        // Done when the list has names and is the same size twice in a row.
        DPPoll(1.5, ^BOOL {
            NSMutableOrderedSet *found = [NSMutableOrderedSet orderedSet];
            DPAXWalk(picker, 0, ^BOOL(id el) {
                NSString *label = DPAXLabel(el);
                if (DPAXIsButton(el, nil) && label.length) [found addObject:label];
                return found.count > 5000;
            });
            BOOL stable = found.count && found.count == lastCount;
            lastCount = found.count;
            names = found.array;
            return stable;
        }, ^(BOOL ok) {
            if (!names.count) return close(nil, @"the icon picker has no named icons");
            close(@{ @"count": @(names.count), @"names": names }, nil);
        });
    });
}

#pragma mark - Agent logos on agent groups

// A group named after an agent ("Claude", "Codex", "GPT", "Gemini") shows that agent's mark in place
// of its icon. The marks are Dia's own assets. The OpenAI mark is a template, so Dia tints it.
// The part of an image that is not transparent, in the image's own points.
static NSRect DPOpaqueBounds(NSImage *img) {
    NSInteger w = 256, h = (NSInteger)MAX(1, 256 * img.size.height / MAX(img.size.width, 1));
    NSBitmapImageRep *rep = [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL pixelsWide:w pixelsHigh:h bitsPerSample:8 samplesPerPixel:4 hasAlpha:YES isPlanar:NO colorSpaceName:NSDeviceRGBColorSpace bytesPerRow:0 bitsPerPixel:0];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:rep];
    [img drawInRect:NSMakeRect(0, 0, w, h)];
    [NSGraphicsContext restoreGraphicsState];
    NSInteger x0 = w, y0 = h, x1 = -1, y1 = -1;
    unsigned char *px = rep.bitmapData; NSInteger bpr = rep.bytesPerRow;
    for (NSInteger y = 0; y < h; y++) for (NSInteger x = 0; x < w; x++)
        if (px[y * bpr + x * 4 + 3] > 24) { x0 = MIN(x0, x); x1 = MAX(x1, x); y0 = MIN(y0, y); y1 = MAX(y1, y); }
    if (x1 < 0) return NSMakeRect(0, 0, img.size.width, img.size.height);
    CGFloat sx = img.size.width / w, sy = img.size.height / h;
    // Bitmap rows run top down; image points run bottom up.
    return NSMakeRect(x0 * sx, (h - 1 - y1) * sy, (x1 - x0 + 1) * sx, (y1 - y0 + 1) * sy);
}

static char DPAgentLogoKey, DPAgentOrigKey;
static BOOL DPIsAgentLogo(NSImage *img) { return img && objc_getAssociatedObject(img, &DPAgentLogoKey) != nil; }
static NSImage *DPAgentLogo(NSString *title) {
    static NSMutableDictionary<NSString *, id> *cache;
    if (!cache) cache = [NSMutableDictionary dictionary];
    if (!title.length) return nil;
    // Bundle, asset, and whether Dia tints it. Claude and Gemini keep their brand colors.
    NSDictionary *map = @{ @"Claude": @[ @"ARCClients_BaseAssets", @"ClaudeIcon", @NO ],
                           @"Codex": @[ @"BoostBrowser_TabUI", @"CodingCodex", @YES ],
                           @"GPT": @[ @"BoostBrowser_TabUI", @"CodingCodex", @YES ],
                           @"Gemini": @[ @"BoostBrowser_SupertabFrontend", @"GeminiIcon", @NO ] };
    NSArray *where = map[title];
    if (!where) return nil;
    id hit = cache[title];
    if (hit) return hit == NSNull.null ? nil : hit;
    NSString *path = [NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:[where[0] stringByAppendingString:@".bundle"]];
    NSImage *src = [[NSBundle bundleWithPath:path] imageForResource:where[1]];
    NSImage *img = nil;
    if (src) {
        // Trim the asset's transparent margin, then fill the 14 x 14 icon box, as Dia's own symbols do.
        NSRect from = DPOpaqueBounds(src);
        img = [NSImage imageWithSize:NSMakeSize(14, 14) flipped:NO drawingHandler:^BOOL(NSRect r) {
            CGFloat k = MIN(NSWidth(r) / NSWidth(from), NSHeight(r) / NSHeight(from));
            NSSize sz = NSMakeSize(NSWidth(from) * k, NSHeight(from) * k);
            NSRect to = NSMakeRect(NSMidX(r) - sz.width / 2, NSMidY(r) - sz.height / 2, sz.width, sz.height);
            [src drawInRect:to fromRect:from operation:NSCompositingOperationSourceOver fraction:1];
            return YES;
        }];
        img.template = [where[2] boolValue];
        objc_setAssociatedObject(img, &DPAgentLogoKey, @YES, OBJC_ASSOCIATION_RETAIN);
    }
    cache[title] = img ?: NSNull.null;
    return img;
}

static NSString *DPLabelText(NSView *v) {
    if ([v respondsToSelector:@selector(stringValue)]) { NSString *t = [(id)v stringValue]; if (t.length) return t; }
    NSString *t = [v accessibilityLabel] ?: [v accessibilityValue];
    if ([t isKindOfClass:NSString.class] && t.length) return t;
    for (NSView *k in v.subviews) { NSString *k2 = DPLabelText(k); if (k2.length) return k2; }
    return nil;
}

// The group title next to a group icon view: the label in the same header row.
static NSString *DPGroupTitleNear(NSView *iconView) {
    NSView *header = iconView.superview.superview;
    for (NSView *v in header.subviews)
        if ([NSStringFromClass(v.class) containsString:@"TruncatingLabel"]) return DPLabelText(v);
    return nil;
}

static void DPAgentIcon_setImage(NSImageView *self, SEL _cmd, NSImage *img) {
    // Keep Dia's own icon, so a group that stops being an agent group gets it back.
    if (img && !DPIsAgentLogo(img)) objc_setAssociatedObject(self, &DPAgentOrigKey, img, OBJC_ASSOCIATION_RETAIN);
    if (DPIsAgentLogo(img)) img = objc_getAssociatedObject(self, &DPAgentOrigKey);
    NSImage *logo = DPAgentLogo(DPGroupTitleNear(self));
    struct objc_super sup = { self, class_getSuperclass(object_getClass(self)) };
    ((void (*)(struct objc_super *, SEL, id))objc_msgSendSuper)(&sup, _cmd, logo ?: img);
}

// The icon view of a group header: the visible image view in the 16 x 16 box at the start of the header.
static NSImageView *DPGroupIconView(NSView *cell) {
    NSView *found = DPFindView(cell, ^BOOL(NSView *v) {
        return [v isKindOfClass:NSImageView.class] && !v.isHidden && NSWidth(v.frame) <= 16 && NSWidth(v.superview.frame) == 16 && NSHeight(v.superview.frame) == 16;
    });
    return (NSImageView *)found;
}

static void DPApplyAgentLogo(NSView *cell) {
    NSImageView *iv = DPGroupIconView(cell);
    if (!iv) return;
    Class base = object_getClass(iv);
    if (![NSStringFromClass(base) hasPrefix:@"DPAgentIcon_"]) {
        NSString *name = [@"DPAgentIcon_" stringByAppendingString:NSStringFromClass(base)];
        Class sub = objc_getClass(name.UTF8String);
        if (!sub) { sub = objc_allocateClassPair(base, name.UTF8String, 0); objc_registerClassPair(sub); }
        class_replaceMethod(sub, @selector(setImage:), (IMP)DPAgentIcon_setImage, "v@:@");
        object_setClass(iv, sub);
    } else {
        class_replaceMethod(base, @selector(setImage:), (IMP)DPAgentIcon_setImage, "v@:@");
    }
    [iv setImage:iv.image];
}

static NSInteger DPApplyAgentLogos(void) {
    NSInteger n = 0;
    for (NSView *cell in DPFindViews(DPDiaTabGroupCell)) { DPApplyAgentLogo(cell); n++; }
    return n;
}

// Dia reuses group cells as the sidebar scrolls and changes. Re-apply after each layout of a cell.
static IMP DPOrigGroupCellLayout;
static void DPGroupCell_layout(NSView *self, SEL _cmd) {
    if (DPOrigGroupCellLayout) ((void (*)(id, SEL))DPOrigGroupCellLayout)(self, _cmd);
    else { struct objc_super sup = { self, class_getSuperclass(object_getClass(self)) }; ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&sup, _cmd); }
    DPApplyAgentLogo(self);
}
static void DPInstallAgentLogos(void) {
    static BOOL done;
    if (done) return;
    done = YES;
    Class c = objc_getClass(DPDiaTabGroupCell);
    if (!c) return;
    Method own = NULL;
    unsigned n = 0;
    Method *ms = class_copyMethodList(c, &n);
    for (unsigned i = 0; i < n; i++) if (method_getName(ms[i]) == @selector(layout)) own = ms[i];
    free(ms);
    if (own) DPOrigGroupCellLayout = method_setImplementation(own, (IMP)DPGroupCell_layout);
    else class_addMethod(c, @selector(layout), (IMP)DPGroupCell_layout, "v@:");
    DPApplyAgentLogos();
}

static void DPCoreHandleInner(NSDictionary *req, DPReplyBlock reply);

// Makes a value safe for NSJSONSerialization. The host writes replies with it, and an
// unencodable value (an NSUUID, an NSValue) throws there and crashes Dia. Measured 2026-12-23.
static id DPJSONSafe(id v) {
    if (!v || v == NSNull.null) return NSNull.null;
    if ([v isKindOfClass:NSString.class]) return v;
    if ([v isKindOfClass:NSNumber.class]) {
        double d = [v doubleValue];
        return (isnan(d) || isinf(d)) ? NSNull.null : v;
    }
    if ([v isKindOfClass:NSUUID.class]) return [v UUIDString];
    if ([v isKindOfClass:NSArray.class]) {
        NSMutableArray *a = [NSMutableArray array];
        for (id x in v) [a addObject:DPJSONSafe(x)];
        return a;
    }
    if ([v isKindOfClass:NSDictionary.class]) {
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        [v enumerateKeysAndObjectsUsingBlock:^(id k, id x, BOOL *stop) { d[[k description]] = DPJSONSafe(x); }];
        return d;
    }
    return [v description];
}

// Test-lab diagnostics: start objects for "walk", one step of a walk, and a plain description.
static id DPScriptTabByID(NSString *tabID) {
    for (id x in [NSApp valueForKey:@"appleScriptWindows"]) for (id q in [x valueForKey:@"appleScriptProfiles"]) for (id y in [q valueForKey:@"appleScriptTabs"]) if ([[y valueForKey:@"tabId"] isEqual:tabID]) return y;
    return nil;
}
static id DPWeakExistential(id obj, const char *ivarName) {
    Ivar dv = obj ? class_getInstanceVariable([obj class], ivarName) : NULL;
    if (!dv) return nil;
    void *(*loadStrong)(void *) = dlsym(RTLD_DEFAULT, "swift_unknownObjectWeakLoadStrong");
    void (*release)(void *) = dlsym(RTLD_DEFAULT, "swift_unknownObjectRelease");
    void *p = loadStrong((uint8_t *)(__bridge void *)obj + ivar_getOffset(dv));
    if (!p) return nil;
    id o = (__bridge id)p;
    release(p);
    return o;
}
static NSWindow *DPLabMainWindow(void) {
    for (NSWindow *w in NSApp.windows) if (DPIsKind(w, DPDiaWindow) && w.identifier.length == 36 && w != DPAgentWindow()) return w;
    return nil;
}
static id DPLabRoot(NSString *root, NSString *tab) {
    if ([root isEqualToString:@"controller"]) return [NSApp valueForKey:@"appleScriptController"];
    if ([root isEqualToString:@"appdelegate"]) return NSApp.delegate;
    if ([root isEqualToString:@"tab"]) return DPScriptTabByID(tab);
    if ([root isEqualToString:@"tabdelegate"]) return DPWeakExistential(DPScriptTabByID(tab), "delegate");
    if ([root isEqualToString:@"window"]) return DPLabMainWindow();
    if ([root isEqualToString:@"windowcontroller"]) return DPLabMainWindow().windowController;
    if ([root isEqualToString:@"browser"]) return DPBrowserOfWindow(DPLabMainWindow());
    if ([root hasPrefix:@"row"]) {  // "row" or "row3": a sidebar tab row view; "row:<tab id>" by Dia tab id
        if ([root hasPrefix:@"row:"]) return DPTabRowByID([root substringFromIndex:4], NULL);
        NSArray *rows = DPAllTabRows(); NSInteger i = [[root substringFromIndex:3] integerValue];
        return i < (NSInteger)rows.count ? rows[i] : nil;
    }
    return nil;
}
// A heap object made by malloc (Swift objects are), so it is safe to send messages to.
static NSHashTable *DPLabClasses;  // every class the runtime knows, filled at the start of each walk
static void DPLabLoadClasses(void) {
    unsigned n = 0; Class *all = objc_copyClassList(&n);
    DPLabClasses = [NSHashTable hashTableWithOptions:NSPointerFunctionsOpaqueMemory | NSPointerFunctionsOpaquePersonality];
    for (unsigned i = 0; i < n; i++) [DPLabClasses addObject:all[i]];
    free(all);
}
// Reads memory without a crash when the address is not mapped.
static BOOL DPLabRead(const void *addr, void *out, size_t len) {
    mach_vm_size_t got = 0;
    return addr && !mach_vm_read_overwrite(mach_task_self(), (mach_vm_address_t)addr, len, (mach_vm_address_t)out, &got) && got == len;
}
static uintptr_t DPLabWord(const void *addr) { uintptr_t w = 0; return DPLabRead(addr, &w, 8) ? w : 0; }
// The size of a heap block. PartitionAlloc blocks are not in a malloc zone: assume 4 KB, and read them safely.
static size_t DPLabSize(const void *p) { return malloc_zone_from_ptr(p) ? malloc_size(p) : 4096; }
// A Swift or Objective-C object: its class is in the class list, or its metaclass has a root metaclass.
static id DPLabHeapObject(void *p) {
    if (!p || ((uintptr_t)p & 7) || (uintptr_t)p < 0x100000000ULL) return nil;
    uintptr_t isa = DPLabWord(p);
    if (isa & 1) isa &= 0x0000000ffffffff8ULL;  // an Objective-C non-pointer isa; a Swift object holds the plain metadata pointer
    if (!isa || (isa & 7)) return nil;
    if (!DPLabClasses) DPLabLoadClasses();
    if ([DPLabClasses containsObject:(__bridge id)(void *)isa]) return (__bridge id)p;
    uintptr_t meta = DPLabWord((void *)isa); if (meta & 1) meta &= 0x0000000ffffffff8ULL;
    uintptr_t root = meta ? DPLabWord((void *)meta) : 0; if (root & 1) root &= 0x0000000ffffffff8ULL;
    static uintptr_t rootNS, rootSwift;
    if (!rootNS) { rootNS = (uintptr_t)(__bridge void *)object_getClass(NSObject.class); rootSwift = (uintptr_t)(__bridge void *)object_getClass(objc_getClass("_TtCs12_SwiftObject")); }
    return root && (root == rootNS || root == rootSwift) ? (__bridge id)p : nil;
}
static id DPLabStep(id obj, NSString *k) {
    // "!name" or "!name:2": word 0 (or 2) of a stored property, read raw. "+40": the word at byte 40.
    // "[3": element 3 of a native Swift array storage object (32-byte header, then 8-byte elements).
    // "{3": value 3 of a native Swift dictionary storage object whose values are class references.
    if ([k hasPrefix:@"!"] || [k hasPrefix:@"+"] || [k hasPrefix:@"["] || [k hasPrefix:@"{"]) {
        if (!obj) return nil;
        uint8_t *base = (uint8_t *)(__bridge void *)obj;
        long i = [[k substringFromIndex:1] integerValue];
        if ([k hasPrefix:@"{"]) {
            int8_t scale = 0; DPLabRead(base + 32, &scale, 1);
            uintptr_t values = DPLabWord(base + 56); long seen = 0;
            if (scale < 0 || scale > 20 || !values) return nil;
            for (long b = 0; b < (1L << scale); b++) if (DPLabWord(base + 64 + 8 * (b / 64)) & (1ULL << (b % 64))) { if (seen++ == i) return DPLabHeapObject((void *)DPLabWord((void *)(values + 8 * b))); }
            return nil;
        }
        if ([k hasPrefix:@"["]) {
            long count = (long)DPLabWord(base + 16);
            if (i < 0 || i >= count) return nil;
            return DPLabHeapObject((void *)DPLabWord(base + 32 + 8 * i));
        }
        size_t off = 0;
        if ([k hasPrefix:@"+"]) off = (size_t)i;
        else {
            NSArray *parts = [[k substringFromIndex:1] componentsSeparatedByString:@":"];
            Ivar iv = class_getInstanceVariable([obj class], [parts[0] UTF8String]);
            if (!iv) return nil;
            off = (size_t)ivar_getOffset(iv) + 8 * (size_t)(parts.count > 1 ? [parts[1] integerValue] : 0);
        }
        return DPLabHeapObject((void *)DPLabWord(base + off));
    }
    if ([k hasPrefix:@"#"]) {
        NSInteger i = [[k substringFromIndex:1] integerValue];
        NSArray *a = [obj isKindOfClass:NSArray.class] ? obj : [obj isKindOfClass:NSDictionary.class] ? [obj allValues] : [obj isKindOfClass:NSSet.class] ? [obj allObjects] : nil;
        return i >= 0 && i < (NSInteger)a.count ? a[i] : nil;
    }
    if ([k hasPrefix:@"@"]) { @try { return [obj valueForKey:[k substringFromIndex:1]]; } @catch (NSException *e) { return nil; } }
    if ([k hasPrefix:@"~"]) return DPWeakExistential(obj, [k substringFromIndex:1].UTF8String);
    if ([k hasPrefix:@"."] && [obj respondsToSelector:NSSelectorFromString([k substringFromIndex:1])]) return ((id (*)(id, SEL))objc_msgSend)(obj, NSSelectorFromString([k substringFromIndex:1]));
    return DPSwiftValue(obj, k);
}
static size_t DPLabWordsFrom;
static NSDictionary *DPLabDescribe(id obj, BOOL desc) {
    if (!obj) return @{ @"class": @"nil" };
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    out[@"class"] = NSStringFromClass([obj class]);
    out[@"ptr"] = [NSString stringWithFormat:@"%p", (__bridge void *)obj];
    BOOL native = [NSStringFromClass(object_getClass(obj)) hasPrefix:@"_TtGCs"];
    NSMutableArray *ivars = [NSMutableArray array];
    if (!native) {
    if ([obj respondsToSelector:sel_registerName("_safeSwiftDebugPrintAllFields")]) out[@"fields"] = [((id (*)(id, SEL))objc_msgSend)(obj, sel_registerName("_safeSwiftDebugPrintAllFields")) description] ?: @"";
    if ([obj respondsToSelector:@selector(count)]) out[@"count"] = @([obj count]);
    if ([obj isKindOfClass:NSDictionary.class]) { NSMutableArray *ks = [NSMutableArray array]; for (id key in obj) { [ks addObject:[NSString stringWithFormat:@"%@ -> %@", [[key description] substringToIndex:MIN((NSUInteger)80, [key description].length)], NSStringFromClass([obj[key] class])]]; if (ks.count > 30) break; } out[@"keys"] = ks; }
    if ([obj isKindOfClass:NSArray.class]) { NSMutableArray *cs = [NSMutableArray array]; for (id e in obj) { [cs addObject:NSStringFromClass([e class])]; if (cs.count > 30) break; } out[@"elements"] = cs; }
    if (desc) { NSString *d = [obj description] ?: @""; out[@"description"] = [d substringToIndex:MIN((NSUInteger)2000, d.length)]; }
    for (Class c = [obj class]; c && c != NSObject.class; c = class_getSuperclass(c)) {
        unsigned n = 0; Ivar *iv = class_copyIvarList(c, &n);
        for (unsigned i = 0; i < n; i++) [ivars addObject:[NSString stringWithFormat:@"%s +%td", ivar_getName(iv[i]), ivar_getOffset(iv[i])]];
        free(iv);
        if (ivars.count > 60) break;
    }
    }  // Swift native storage (arrays, dictionaries, sets) gets only the raw words: Foundation calls on it can crash.
    out[@"ivars"] = ivars;
    // The first words of the object, each with the class of the heap object it points to.
    uint8_t *base = (uint8_t *)(__bridge void *)obj;
    size_t size = DPLabSize(base);
    NSMutableArray *words = [NSMutableArray array];
    for (size_t off = DPLabWordsFrom; off + 8 <= size && off < DPLabWordsFrom + 8 * 40; off += 8) {
        void *w = (void *)DPLabWord(base + off);
        id o = off ? DPLabHeapObject(w) : nil;
        [words addObject:[NSString stringWithFormat:@"+%zu %p%@", off, w, o ? [@" " stringByAppendingString:NSStringFromClass(object_getClass(o)) ?: @"?"] : @""]];
    }
    out[@"size"] = @(size);
    out[@"words"] = words;
    return out;
}


// Test-lab tools for Dia's Swift closures. Dia keeps many operations as closures in structs
// (function pointer, then context). "scanptr" finds where a function pointer is stored, by a
// read-only scan of writable memory. "hookrestore" swaps one stored pointer for a logging
// trampoline with the same Swift calling convention. Both work only in the lab Dia.
static uintptr_t DPDiaSlide(void) {
    for (uint32_t i = 0; i < _dyld_image_count(); i++) if (strstr(_dyld_get_image_name(i), "/Contents/MacOS/Dia")) return (uintptr_t)_dyld_get_image_vmaddr_slide(i);
    return 0;
}
static NSArray *DPLabScan(uintptr_t value, int limit) {
    NSMutableArray *hits = [NSMutableArray array];
    mach_vm_address_t addr = 0; mach_vm_size_t size = 0; natural_t depth = 0;
    static uint64_t buf[1 << 17];  // 1 MB
    while (hits.count < (NSUInteger)limit) {
        vm_region_submap_info_data_64_t info; mach_msg_type_number_t count = VM_REGION_SUBMAP_INFO_COUNT_64;
        if (mach_vm_region_recurse(mach_task_self(), &addr, &size, &depth, (vm_region_recurse_info_t)&info, &count)) break;
        if (info.is_submap) { depth++; continue; }
        if ((info.protection & (VM_PROT_READ | VM_PROT_WRITE)) == (VM_PROT_READ | VM_PROT_WRITE) && !(info.protection & VM_PROT_EXECUTE) && size < (1ULL << 34)) {
            for (mach_vm_address_t a = addr; a < addr + size && hits.count < (NSUInteger)limit; a += sizeof buf) {
                mach_vm_size_t n = MIN((mach_vm_size_t)sizeof buf, addr + size - a), got = 0;
                if (mach_vm_read_overwrite(mach_task_self(), a, n, (mach_vm_address_t)buf, &got) || got != n) continue;
                for (size_t k = 0; k < n / 8; k++) if (buf[k] == value && (uintptr_t)(a + 8 * k) != (uintptr_t)&buf[k]) [hits addObject:[NSString stringWithFormat:@"0x%llx", a + 8 * k]];
            }
        }
        addr += size;
    }
    return hits;
}
typedef void (*DPRestoreFn)(void *res, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5, void *ctx) __attribute__((swiftcall));
static DPRestoreFn DPRestoreOrig;
static NSMutableArray *DPRestoreLog;
__attribute__((swiftcall)) static void DPRestoreHook(__attribute__((swift_indirect_result)) void *res, uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, uint64_t a4, uint64_t a5, __attribute__((swift_context)) void *ctx) {
    if (!DPRestoreLog) DPRestoreLog = [NSMutableArray array];
    [DPRestoreLog addObject:[NSString stringWithFormat:@"ctx=%p a0=0x%llx a1=0x%llx a2=0x%llx a3=0x%llx a4=0x%llx a5=0x%llx", ctx, a0, a1, a2, a3, a4, a5]];
    DPRestoreOrig(res, a0, a1, a2, a3, a4, a5, ctx);
}


// Test-lab Swift runtime helpers: a type's metadata by mangled name, its size, and its stored
// fields with their offsets, read from the reflection metadata (no private symbols needed).
static const void *DPSwiftMetadata(const char *mangled) {
    const void *(*get)(const char *, size_t, const void *, const void *const *) = dlsym(RTLD_DEFAULT, "swift_getTypeByMangledNameInContext");
    return get ? get(mangled, strlen(mangled), NULL, NULL) : NULL;
}
static size_t DPSwiftSize(const void *meta) { return meta ? *(size_t *)((uint8_t *)((void **)meta)[-1] + 0x40) : 0; }
static void *DPRel(const void *field) { int32_t r = *(const int32_t *)field; return r ? (uint8_t *)field + r : NULL; }
// name -> [offset, mangled type name] for a struct's stored fields.
static NSDictionary *DPSwiftStructFields(const void *meta) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    if (!meta || *(uintptr_t *)meta != 0x200) return out;  // struct metadata only
    const uint8_t *desc = ((const uint8_t **)meta)[1];
    const uint8_t *fd = DPRel(desc + 16);
    uint32_t n = *(const uint32_t *)(desc + 20), vec = *(const uint32_t *)(desc + 24);
    const uint32_t *offsets = (const uint32_t *)((const uint8_t *)meta + 8 * vec);
    if (!fd) return out;
    uint16_t recSize = *(const uint16_t *)(fd + 10);
    uint32_t nrec = *(const uint32_t *)(fd + 12);
    for (uint32_t i = 0; i < nrec && i < n; i++) {
        const uint8_t *rec = fd + 16 + i * recSize;
        const char *name = DPRel(rec + 8), *type = DPRel(rec + 4);
        if (name) out[@(name)] = @[ @(offsets[i]), type ? [NSString stringWithFormat:@"%.40s", type] : @"" ];
    }
    return out;
}

static const void *DPFieldTypeMeta(const void *meta, NSString *field);
typedef struct { uint64_t a, b; } DPSwiftStr;
// A +1 Swift String made from an NSString, with Foundation's own bridge.
// Foundation.URL from an NSURL. The bridge returns the URL (two words) through an indirect result
// pointer in x8, so a plain C call that expects x0/x1 lets it write through a random x8.
typedef struct { void *obj, *wt; } DPURLValue;
static BOOL DPSwiftURL(NSURL *u, DPURLValue *out) {
    typedef void (*Bridge)(__attribute__((swift_indirect_result)) void *, void *) __attribute__((swiftcall));
    Bridge b = (Bridge)dlsym(RTLD_DEFAULT, "$s10Foundation3URLV36_unconditionallyBridgeFromObjectiveCyACSo5NSURLCSgFZ");
    if (!b || !u) return NO;
    uint64_t buf[8] = { 0 };
    b(buf, (__bridge void *)u);
    out->obj = (void *)buf[0]; out->wt = (void *)buf[1];
    return YES;
}
static DPSwiftStr DPSwiftString(NSString *s) {
    static DPSwiftStr (*bridge)(void *);
    if (!bridge) bridge = dlsym(RTLD_DEFAULT, "$sSS10FoundationE36_unconditionallyBridgeFromObjectiveCySSSo8NSStringCSgFZ");
    return bridge((__bridge void *)s);
}
static void *DPVWT(const void *meta, int slot) { return *(void **)((uint8_t *)((void **)meta)[-1] + 8 * slot); }
// Writes Optional<payload>.none at p, through the payload type's storeEnumTagSinglePayload witness.
static void DPStoreNone(void *p, const void *payloadMeta) { ((void (*)(void *, unsigned, unsigned, const void *))DPVWT(payloadMeta, 7))(p, 1, 1, payloadMeta); }
typedef void (*DPSubjectGet)(__attribute__((swift_indirect_result)) void *res, __attribute__((swift_context)) void *subject) __attribute__((swiftcall));
typedef void (*DPSubjectSend)(const void *value, __attribute__((swift_context)) void *subject) __attribute__((swiftcall));
typedef void (*DPValueDestroy)(void *value, const void *meta);
// Changes fields of the State in a row's TabContentViewModel and publishes it with send(_:).
// "set" maps a field name to a number (Bool or Int fields) or, for an Optional UUID field, a UUID string or null.
static NSDictionary *DPTabStateSet(NSView *row, NSDictionary *set, NSString **err) {
    id cv = DPSwiftValue(row, @"coalescedContentView");
    if (!cv) { id views = DPSwiftValue(row, @"contentViews"); if ([views isKindOfClass:NSDictionary.class]) cv = [[views allValues] firstObject]; }
    id vm = DPSwiftValue(cv, @"viewModel");
    id subject = DPSwiftValue(vm, @"stateSubject");
    const void *meta = DPSwiftMetadata("5TabUI19TabContentViewModelC5StateV");
    DPSubjectGet get = (DPSubjectGet)dlsym(RTLD_DEFAULT, "$s7Combine19CurrentValueSubjectC5valuexvg");
    DPSubjectSend send = (DPSubjectSend)dlsym(RTLD_DEFAULT, "$s7Combine19CurrentValueSubjectC4sendyyxF");
    if (!subject || !meta || !get || !send) { *err = [NSString stringWithFormat:@"missing: subject=%d meta=%d get=%d send=%d", !!subject, !!meta, !!get, !!send]; return nil; }
    NSDictionary *fields = DPSwiftStructFields(meta);
    size_t size = DPSwiftSize(meta);
    if (size < 64 || size > 4096) { *err = @"bad State size"; return nil; }
    uint8_t *buf = calloc(1, size);
    get(buf, (__bridge void *)subject);
    NSMutableArray *changed = [NSMutableArray array];
    for (NSString *name in set) {
        NSArray *f = fields[name];
        if (!f) { [changed addObject:[NSString stringWithFormat:@"%@: no such field", name]]; continue; }
        size_t off = [f[0] unsignedLongValue]; NSString *type = f[1]; id v = set[name];
        if ([name isEqualToString:@"sidebarSubtitle"] || [name isEqualToString:@"browserUseCursorContentID"]) {
            // Optional<TabBarSubtitle> or Optional<ContentPaneID>: destroy the old value, then write .none or a new value.
            const void *optMeta = DPFieldTypeMeta(meta, name), *payMeta = optMeta ? ((const void **)optMeta)[2] : NULL;
            if (!payMeta) { [changed addObject:[NSString stringWithFormat:@"%@: no type metadata", name]]; continue; }
            ((void (*)(void *, const void *))DPVWT(optMeta, 1))(buf + off, optMeta);
            if (![v isKindOfClass:NSString.class]) DPStoreNone(buf + off, payMeta);
            else {
                DPSwiftStr str = DPSwiftString(v);
                memcpy(buf + off, &str, 16);
                if ([name isEqualToString:@"sidebarSubtitle"]) {
                    const void *iconOpt = DPFieldTypeMeta(payMeta, @"inlineIconPlacement"), *symOpt = DPFieldTypeMeta(payMeta, @"trailingSFSymbol");
                    DPStoreNone(buf + off + 16, ((const void **)iconOpt)[2]);
                    DPStoreNone(buf + off + 32, ((const void **)symOpt)[2]);
                    buf[off + 48] = [set[@"isStatusText"] boolValue];
                }
            }
            [changed addObject:[NSString stringWithFormat:@"%@ @%zu = %@", name, off, v]];
            continue;
        }
        if ([name isEqualToString:@"isStatusText"]) continue;
        if ([type hasPrefix:@"Sb"]) buf[off] = [v boolValue];
        else if ([type hasPrefix:@"Si"]) *(long *)(buf + off) = [v longValue];
        else { [changed addObject:[NSString stringWithFormat:@"%@: type %@ not supported", name, type]]; continue; }
        [changed addObject:[NSString stringWithFormat:@"%@ @%zu %@ = %@", name, off, type, v]];
    }
    if (set.count) send(buf, (__bridge void *)subject);
    ((DPValueDestroy)*(void **)((uint8_t *)((void **)meta)[-1] + 0x8))(buf, meta);
    free(buf);
    NSString *d = [DPSwiftValue(subject, @"currentValue") description] ?: @"";
    return @{ @"changed": changed, @"size": @(size), @"state": d };
}

// ---------- the agent's line under a tab title ----------
// Dia builds the second line of a row only from its own sources, and rebuilds the row on select,
// title change and more. So the core keeps the wanted line per Dia tab id and checks twice a second.
// When the row shows something else, it sets the line again. Clearing removes only our own line.
typedef void *(*DPStrToNSFn)(uint64_t a, uint64_t b) __attribute__((swiftcall));
static NSMutableDictionary<NSString *, NSDictionary *> *DPRowLines;   // Dia tab id -> {text, status}
static NSTimer *DPRowLineTimer;

// The row's current second line, or nil.
static NSString *DPRowSubtitleNow(NSView *row) {
    id cv = DPSwiftValue(row, @"coalescedContentView");
    id subject = DPSwiftValue(DPSwiftValue(cv, @"viewModel"), @"stateSubject");
    const void *meta = DPSwiftMetadata("5TabUI19TabContentViewModelC5StateV");
    DPSubjectGet get = (DPSubjectGet)dlsym(RTLD_DEFAULT, "$s7Combine19CurrentValueSubjectC5valuexvg");
    DPStrToNSFn toNS = (DPStrToNSFn)dlsym(RTLD_DEFAULT, "$sSS10FoundationE19_bridgeToObjectiveCSo8NSStringCyF");
    if (!subject || !meta || !get || !toNS) return nil;
    NSArray *f = DPSwiftStructFields(meta)[@"sidebarSubtitle"];
    const void *optMeta = DPFieldTypeMeta(meta, @"sidebarSubtitle"), *payMeta = optMeta ? ((const void **)optMeta)[2] : NULL;
    size_t size = DPSwiftSize(meta);
    if (!f || !payMeta || size < 64 || size > 4096) return nil;
    size_t off = [f[0] unsignedLongValue];
    uint8_t *buf = calloc(1, size);
    get(buf, (__bridge void *)subject);
    NSString *text = nil;
    unsigned tag = ((unsigned (*)(const void *, unsigned, const void *))DPVWT(payMeta, 6))(buf + off, 1, payMeta);
    if (tag == 0) { uint64_t *w = (uint64_t *)(buf + off); text = (__bridge_transfer NSString *)toNS(w[0], w[1]); }
    ((void (*)(void *, const void *))DPVWT(meta, 1))(buf, meta);
    free(buf);
    return text;
}

static void DPRowLinesTick(void) {
    for (NSString *tabID in DPRowLines.allKeys) {
        NSDictionary *want = DPRowLines[tabID];
        NSView *row = DPTabRowByID(tabID, NULL);
        if (!row) {
            // The row is not drawn now (another space, or the tab closed). Keep the line for 10 minutes.
            NSMutableDictionary *m = [want mutableCopy];
            if (!m[@"missSince"]) m[@"missSince"] = NSDate.date;
            if (-[m[@"missSince"] timeIntervalSinceNow] > 600) [DPRowLines removeObjectForKey:tabID]; else DPRowLines[tabID] = m;
            continue;
        }
        if (want[@"missSince"]) { NSMutableDictionary *m = [want mutableCopy]; [m removeObjectForKey:@"missSince"]; DPRowLines[tabID] = want = m; }
        NSString *now = DPRowSubtitleNow(row), *text = want[@"text"];
        if ([text isKindOfClass:NSString.class]) {
            if (![now isEqualToString:text]) { NSString *e = nil; DPTabStateSet(row, @{ @"sidebarSubtitle": text, @"isStatusText": want[@"status"] ?: @NO }, &e); }
        } else {
            NSString *mine = want[@"last"];
            if (mine && [now isEqualToString:mine]) { NSString *e = nil; DPTabStateSet(row, @{ @"sidebarSubtitle": [NSNull null] }, &e); }
            [DPRowLines removeObjectForKey:tabID];
        }
    }
    if (!DPRowLines.count) { [DPRowLineTimer invalidate]; DPRowLineTimer = nil; }
}

static void DPSetRowLine(NSString *tabID, NSString *text, BOOL status) {
    if (!DPRowLines) DPRowLines = [NSMutableDictionary dictionary];
    NSString *last = [DPRowLines[tabID][@"text"] isKindOfClass:NSString.class] ? DPRowLines[tabID][@"text"] : DPRowLines[tabID][@"last"];
    DPRowLines[tabID] = text.length ? @{ @"text": text, @"status": @(status) } : @{ @"text": [NSNull null], @"last": last ?: @"" };
    DPRowLinesTick();
    if (DPRowLines.count && !DPRowLineTimer) {
        DPRowLineTimer = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) { DPRowLinesTick(); }];
        [NSRunLoop.mainRunLoop addTimer:DPRowLineTimer forMode:NSRunLoopCommonModes];
    }
}

static const void *DPClassFieldMeta(Class cls, NSString *field);
static NSString *DPTypeName(const void *meta);
typedef void *(*DPStrToNS)(uint64_t a, uint64_t b) __attribute__((swiftcall));
// Lab only: sets a tab's agent status at its source, so that it survives Dia's own recompute of the row.
// It writes the inputs of TabStatusController (taskChat.agent, browserUse.paneActivity[content].isActive)
// and the copies that CoalescedTabContentController rebuilds the row from (status, toolLabel,
// shownLiveItemSubtitle). Field offsets come from the Swift reflection metadata at run time.
static NSDictionary *DPAgentStatusSet(NSView *row, NSDictionary *set, NSString *content, NSString **err) {
    id cv = DPSwiftValue(row, @"coalescedContentView"), vm = DPSwiftValue(cv, @"viewModel");
    id C = DPLabStep(vm, @"~delegate");
    Class cc = NSClassFromString(@"TabUI.CoalescedTabContentController"), sc = NSClassFromString(@"TabUI.TabStatusController");
    if (!C || object_getClass(C) != cc) { *err = @"no CoalescedTabContentController"; return nil; }
    uint8_t *c = (uint8_t *)(__bridge void *)C;
    NSMutableDictionary *offs = [NSMutableDictionary dictionary];
    {   // field offsets of both classes, by name
        for (Class k in @[ cc, sc ]) {
            const uint8_t *desc = *(const uint8_t **)((uint8_t *)(__bridge void *)k + 0x40), *fd = DPRel(desc + 16);
            uint32_t nf = *(const uint32_t *)(desc + 36), fovo = *(const uint32_t *)(desc + 40);
            uint16_t rs = *(const uint16_t *)(fd + 10); uint32_t nr = *(const uint32_t *)(fd + 12);
            for (uint32_t i = 0; i < nr && i < nf; i++) { const char *nm = DPRel(fd + 16 + i * rs + 8); if (nm) offs[[NSString stringWithFormat:@"%@.%s", k == cc ? @"C" : @"S", nm]] = @(((uintptr_t *)(__bridge void *)k)[fovo + i]); }
        }
    }
    #define OFF(n) ((size_t)[offs[n] unsignedLongValue])
    if (!offs[@"C.status"] || !offs[@"C.statusController"] || !offs[@"S.taskChat"] || !offs[@"S.browserUse"]) { *err = @"field offsets not found"; return nil; }
    uint8_t *S = *(uint8_t **)(c + OFF(@"C.statusController"));
    if (!S || object_getClass((__bridge id)(void *)S) != sc) { *err = @"no TabStatusController"; return nil; }
    const void *stMeta = DPSwiftMetadata("5TabUI19TabStatusControllerC5StateV");
    NSDictionary *sf = DPSwiftStructFields(stMeta);
    NSMutableArray *done = [NSMutableArray array];
    uint8_t *st = c + OFF(@"C.status"), *agent = S + OFF(@"S.taskChat");  // ChatStatus.agent is at +0
    // Bool and Int fields: C.status and the matching TabAgentActivity input.
    NSDictionary *map = @{ @"isAgentWorking": @0, @"isWaitingForUser": @1, @"isAgentUnread": @2 };
    for (NSString *k in map) if (set[k]) { BOOL b = [set[k] boolValue]; st[[sf[k][0] intValue]] = b; agent[[map[k] intValue]] = b; [done addObject:k]; }
    if (set[@"doneStickerCount"]) { long n = [set[@"doneStickerCount"] longValue]; *(long *)(st + [sf[@"doneStickerCount"][0] intValue]) = n; *(long *)(agent + 8) = n; [done addObject:@"doneStickerCount"]; }
    // The browser-use cursor: C.status.browserUseControlledContentID and paneActivity[content].isActive.
    if (set[@"cursor"]) {
        BOOL on = [set[@"cursor"] boolValue];
        const void *optMeta = DPFieldTypeMeta(stMeta, @"browserUseControlledContentID"), *pay = ((const void **)optMeta)[2];
        uint8_t *p = st + [sf[@"browserUseControlledContentID"][0] intValue];
        ((void (*)(void *, const void *))DPVWT(optMeta, 1))(p, optMeta);
        if (on && content) { DPSwiftStr str = DPSwiftString(content); memcpy(p, &str, 16); } else DPStoreNone(p, pay);
        // paneActivity: native dictionary storage; find the bucket whose key is the content id.
        uint8_t *storage = *(uint8_t **)(S + OFF(@"S.browserUse") + 8);
        long count = DPLabWord(storage + 16); int scale = (int)(int8_t)(DPLabWord(storage + 32) & 0xff);
        DPStrToNS toNS = (DPStrToNS)dlsym(RTLD_DEFAULT, "$sSS10FoundationE19_bridgeToObjectiveCSo8NSStringCyF");
        const void *bu = DPClassFieldMeta(sc, @"browserUse"), *dm = DPFieldTypeMeta(bu, @"paneActivity"), *valMeta = dm ? ((const void **)dm)[3] : NULL;
        size_t stride = valMeta ? *(size_t *)((uint8_t *)((void **)valMeta)[-1] + 0x48) : 0;
        BOOL hit = NO;
        if (count > 0 && scale > 0 && scale < 20 && stride && toNS && content) {
            uint8_t *keys = (uint8_t *)DPLabWord(storage + 48), *vals = (uint8_t *)DPLabWord(storage + 56); uint64_t *bits = (uint64_t *)(storage + 64);
            for (long i = 0; i < (1L << scale); i++) if (bits[i / 64] & (1ULL << (i % 64))) {
                uint64_t *kp = (uint64_t *)(keys + 16 * i);
                NSString *ks = (__bridge_transfer NSString *)toNS(kp[0], kp[1]);
                if ([ks caseInsensitiveCompare:content] == NSOrderedSame) { vals[stride * i] = on; hit = YES; }
            }
        }
        [done addObject:[NSString stringWithFormat:@"cursor (paneActivity %@, %ld panes)", hit ? @"set" : @"not found", count]];
    }
    // waitingQuestion: Optional<String> in C.status and in S.taskChat.question (ChatStatus +16).
    if (set[@"waitingQuestion"]) {
        const void *om = DPFieldTypeMeta(stMeta, @"waitingQuestion");
        uint8_t *targets[2] = { st + [sf[@"waitingQuestion"][0] intValue], agent + 16 };
        for (int i = 0; i < 2; i++) {
            ((void (*)(void *, const void *))DPVWT(om, 1))(targets[i], om);
            if ([set[@"waitingQuestion"] isKindOfClass:NSString.class]) { DPSwiftStr str = DPSwiftString(set[@"waitingQuestion"]); memcpy(targets[i], &str, 16); } else DPStoreNone(targets[i], ((const void **)om)[2]);
        }
        [done addObject:@"waitingQuestion"];
    }
    // toolLabel: Optional<String> on C.
    if (set[@"toolLabel"] && offs[@"C.toolLabel"]) {
        const void *om = DPClassFieldMeta(cc, @"toolLabel"); uint8_t *p = c + OFF(@"C.toolLabel");
        ((void (*)(void *, const void *))DPVWT(om, 1))(p, om);
        if ([set[@"toolLabel"] isKindOfClass:NSString.class]) { DPSwiftStr str = DPSwiftString(set[@"toolLabel"]); memcpy(p, &str, 16); } else DPStoreNone(p, ((const void **)om)[2]);
        [done addObject:@"toolLabel"];
    }
    // shownLiveItemSubtitle: Optional<LiveItemSubtitle(contentID, subtitle: TabBarSubtitle, completionGeneration)> on C.
    if (set[@"subtitle"] && offs[@"C.shownLiveItemSubtitle"]) {
        const void *om = DPClassFieldMeta(cc, @"shownLiveItemSubtitle"), *pay = ((const void **)om)[2];
        const void *tbs = DPFieldTypeMeta(pay, @"subtitle");
        uint8_t *p = c + OFF(@"C.shownLiveItemSubtitle");
        ((void (*)(void *, const void *))DPVWT(om, 1))(p, om);
        if ([set[@"subtitle"] isKindOfClass:NSString.class] && content) {
            memset(p, 0, DPSwiftSize(pay));
            DPSwiftStr cid = DPSwiftString(content), txt = DPSwiftString(set[@"subtitle"]);
            memcpy(p, &cid, 16); memcpy(p + 16, &txt, 16);
            DPStoreNone(p + 16 + 16, ((const void **)DPFieldTypeMeta(tbs, @"inlineIconPlacement"))[2]);
            DPStoreNone(p + 16 + 32, ((const void **)DPFieldTypeMeta(tbs, @"trailingSFSymbol"))[2]);
            p[16 + 48] = [set[@"isStatusText"] boolValue];
            *(long *)(p + 72) = 0;
        } else DPStoreNone(p, pay);
        [done addObject:@"subtitle"];
    }
    // Copy C.status into the current value of TabStatusController._state (a CurrentValueSyncChannel<State>),
    // so a row controller that subscribes later reads the same state.
    NSString *channel = @"not found";
    if (offs[@"S._state"]) {
        uint8_t *ch = *(uint8_t **)(S + OFF(@"S._state"));
        Class chc = ch ? object_getClass((__bridge id)(void *)ch) : nil;
        const uint8_t *desc = chc ? *(const uint8_t **)((uint8_t *)(__bridge void *)chc + 0x40) : NULL, *fd = desc ? DPRel(desc + 16) : NULL;
        if (fd && [DPTypeName((__bridge void *)chc) hasPrefix:@"Core.CurrentValueSyncChannel<TabUI.TabStatusController.State>"]) {
            uint32_t nf = *(const uint32_t *)(desc + 36), fovo = *(const uint32_t *)(desc + 40);
            uint16_t rs = *(const uint16_t *)(fd + 10); uint32_t nr = *(const uint32_t *)(fd + 12);
            for (uint32_t i = 0; i < nr && i < nf; i++) { const char *nm = DPRel(fd + 16 + i * rs + 8);
                if (nm && !strcmp(nm, "value")) { uintptr_t vo = ((uintptr_t *)(__bridge void *)chc)[fovo + i];
                    ((void (*)(void *, const void *, const void *))DPVWT(stMeta, 3))(ch + vo, st, stMeta);  // assignWithCopy
                    channel = [NSString stringWithFormat:@"value @%lu updated", vo]; } }
        }
    }
    [done addObject:[NSString stringWithFormat:@"channel %@", channel]];
    #undef OFF
    id sbox = DPSwiftValue(C, @"status"), tc = DPSwiftValue((__bridge id)(void *)S, @"taskChat");
    return @{ @"done": done, @"C.status": [sbox description] ?: @"", @"S.taskChat": [tc description] ?: @"",
              @"S.browserUse": [DPSwiftValue((__bridge id)(void *)S, @"browserUse") description] ?: @"", @"C.toolLabel": [DPSwiftValue(C, @"toolLabel") description] ?: @"nil",
              @"C.shownLiveItemSubtitle": [DPSwiftValue(C, @"shownLiveItemSubtitle") description] ?: @"nil" };
}


// Applies the signals at their source and, with push, publishes the matching row view-model fields now.
// Dia's next recompute of the row derives the same values from the source.
static NSDictionary *DPAgentStatusApply(NSView *row, NSDictionary *set, NSString *content, BOOL push, NSString **err) {
    NSDictionary *r = DPAgentStatusSet(row, set, content, err);
    if (!r || !push) return r;
    NSMutableDictionary *v = [NSMutableDictionary dictionary];
    for (NSString *k in @[ @"isAgentWorking", @"isWaitingForUser", @"doneStickerCount" ]) if (set[k]) v[k] = set[k];
    if (set[@"isAgentUnread"]) v[@"isUnread"] = set[@"isAgentUnread"];
    if (set[@"cursor"]) { v[@"browserUseCursorContentID"] = [set[@"cursor"] boolValue] && content ? content : [NSNull null]; v[@"showsBrowserUseHand"] = set[@"cursor"]; }
    if (set[@"isWaitingForUser"] || set[@"waitingQuestion"]) {
        BOOL waiting = set[@"isWaitingForUser"] ? [set[@"isWaitingForUser"] boolValue] : NO;
        NSString *q = [set[@"waitingQuestion"] isKindOfClass:NSString.class] ? set[@"waitingQuestion"] : @"Waiting for you";
        // The row line belongs to rowline when it keeps one for this tab.
        NSString *tid = DPRowTabID(row);
        if (!(tid && [DPRowLines[tid][@"text"] isKindOfClass:NSString.class])) { v[@"sidebarSubtitle"] = waiting ? q : [NSNull null]; v[@"isStatusText"] = @YES; }
    }
    NSString *e2 = nil; NSDictionary *pr = DPTabStateSet(row, v, &e2);
    NSMutableDictionary *m = [r mutableCopy]; m[@"pushed"] = pr ? pr[@"changed"] : (e2 ?: @"failed");
    return m;
}

// ---------- the agent's signals on a row, kept ----------
// Dia changes the row's signals from its own sources: it clears the done check when the user opens
// the tab (its unread logic), and it can recompute the others on select. The core keeps the wanted
// signals per Dia tab id and checks twice a second. It reads the row's fields and applies the wanted
// signals again only when they differ. An entry ends when every signal is off, or when the tab is gone.
static NSMutableDictionary<NSString *, NSDictionary *> *DPSignalWants;  // Dia tab id -> {set, content}
static NSTimer *DPSignalTimer;
static NSArray<NSString *> *DPSignalKeys(void) { return @[ @"cursor", @"isAgentWorking", @"isWaitingForUser", @"waitingQuestion", @"isAgentUnread", @"doneStickerCount" ]; }
static NSDictionary *DPSignalOff(void) { return @{ @"cursor": @NO, @"isAgentWorking": @NO, @"isWaitingForUser": @NO, @"waitingQuestion": [NSNull null], @"isAgentUnread": @NO, @"doneStickerCount": @0 }; }
static void DPKeepSignals(NSString *tabID, NSDictionary *set, NSString *content, BOOL endWithGroup);
static BOOL DPSignalsOff(NSDictionary *set) {
    return ![set[@"cursor"] boolValue] && ![set[@"isAgentWorking"] boolValue] && ![set[@"isWaitingForUser"] boolValue] && ![set[@"isAgentUnread"] boolValue] && [set[@"doneStickerCount"] longValue] == 0;
}
// The row's shown signals: cursor (content id set), isAgentWorking, isWaitingForUser, doneStickerCount.
static NSDictionary *DPRowSignalsNow(NSView *row) {
    id cv = DPSwiftValue(row, @"coalescedContentView");
    id subject = DPSwiftValue(DPSwiftValue(cv, @"viewModel"), @"stateSubject");
    const void *meta = DPSwiftMetadata("5TabUI19TabContentViewModelC5StateV");
    DPSubjectGet get = (DPSubjectGet)dlsym(RTLD_DEFAULT, "$s7Combine19CurrentValueSubjectC5valuexvg");
    if (!subject || !meta || !get) return nil;
    NSDictionary *f = DPSwiftStructFields(meta);
    const void *optMeta = DPFieldTypeMeta(meta, @"browserUseCursorContentID"), *payMeta = optMeta ? ((const void **)optMeta)[2] : NULL;
    size_t size = DPSwiftSize(meta);
    if (!f[@"isAgentWorking"] || !f[@"isWaitingForUser"] || !f[@"doneStickerCount"] || !f[@"browserUseCursorContentID"] || !f[@"isTabSelected"] || !payMeta || size < 64 || size > 4096) return nil;
    uint8_t *buf = calloc(1, size);
    get(buf, (__bridge void *)subject);
    unsigned tag = ((unsigned (*)(const void *, unsigned, const void *))DPVWT(payMeta, 6))(buf + [f[@"browserUseCursorContentID"][0] intValue], 1, payMeta);
    NSDictionary *out = @{ @"cursor": @(tag == 0), @"isAgentWorking": @(buf[[f[@"isAgentWorking"][0] intValue]] != 0),
                           @"isWaitingForUser": @(buf[[f[@"isWaitingForUser"][0] intValue]] != 0),
                           @"doneStickerCount": @(*(long *)(buf + [f[@"doneStickerCount"][0] intValue])),
                           @"isTabSelected": @(buf[[f[@"isTabSelected"][0] intValue]] != 0) };
    ((void (*)(void *, const void *))DPVWT(meta, 1))(buf, meta);
    free(buf);
    return out;
}
// Dia's own selection of a row: its selection shape view is shown only on the selected row.
static int DPRowShownSelected(NSView *v) {
    if ([NSStringFromClass(v.class) hasSuffix:@"TabShapeView"]) return v.hidden ? 0 : 1;
    for (NSView *sv in v.subviews) { int r = DPRowShownSelected(sv); if (r >= 0) return r; }
    return -1;
}
// The row's isTabSelected flag: Dia's selection, but off while the done check is wanted.
static void DPFixSelectedFlag(NSView *row, NSDictionary *now, BOOL doneWanted) {
    int shown = DPRowShownSelected(row);
    if (shown < 0 || !now) return;
    BOOL want = shown == 1 && !doneWanted;
    if ([now[@"isTabSelected"] boolValue] != want) { NSString *e = nil; DPTabStateSet(row, @{ @"isTabSelected": @(want) }, &e); }
}
static void DPSignalsTick(void) {
    for (NSString *tabID in DPSignalWants.allKeys) {
        NSDictionary *want = DPSignalWants[tabID], *set = want[@"set"];
        NSView *row = DPTabRowByID(tabID, NULL);
        if (!row) {
            // Not drawn now: another space, a closed group, or a closed tab. A closed tab ends the entry.
            if (!DPScriptTabByID(tabID)) [DPSignalWants removeObjectForKey:tabID];
            continue;
        }
        if ([want[@"endWithGroup"] boolValue] && DPGroupDepth(row) == 0) { DPKeepSignals(tabID, DPSignalOff(), nil, NO); NSString *e = nil; DPAgentStatusApply(row, DPSignalOff(), [want[@"content"] isKindOfClass:NSString.class] ? want[@"content"] : nil, YES, &e); continue; }
        NSDictionary *now = DPRowSignalsNow(row);
        if (!now) continue;
        BOOL same = [now[@"cursor"] boolValue] == [set[@"cursor"] boolValue] && [now[@"isAgentWorking"] boolValue] == [set[@"isAgentWorking"] boolValue]
                 && [now[@"isWaitingForUser"] boolValue] == [set[@"isWaitingForUser"] boolValue] && [now[@"doneStickerCount"] longValue] == [set[@"doneStickerCount"] longValue];
        // Dia draws no done check on the selected row. The row's own isTabSelected flag drives only that
        // choice and the title's fade; the selection highlight comes from elsewhere. So while the done
        // check is wanted, the row's flag stays off. Dia's selection itself does not change.
        if (same) { DPFixSelectedFlag(row, now, [set[@"doneStickerCount"] longValue] > 0); continue; }
        NSString *e = nil;
        DPAgentStatusApply(row, set, [want[@"content"] isKindOfClass:NSString.class] ? want[@"content"] : nil, YES, &e);
        want = [want mutableCopy]; ((NSMutableDictionary *)want)[@"reasserts"] = @([want[@"reasserts"] intValue] + 1); DPSignalWants[tabID] = want;
    }
    if (!DPSignalWants.count) { [DPSignalTimer invalidate]; DPSignalTimer = nil; }
}
static void DPKeepSignals(NSString *tabID, NSDictionary *set, NSString *content, BOOL endWithGroup) {
    if (!tabID) return;
    if (!DPSignalWants) DPSignalWants = [NSMutableDictionary dictionary];
    NSMutableDictionary *full = [@{ @"cursor": @NO, @"isAgentWorking": @NO, @"isWaitingForUser": @NO, @"waitingQuestion": [NSNull null], @"isAgentUnread": @NO, @"doneStickerCount": @0 } mutableCopy];
    [full addEntriesFromDictionary:DPSignalWants[tabID][@"set"] ?: @{}];
    for (NSString *k in DPSignalKeys()) if (set[k]) full[k] = set[k];
    if (![full[@"isWaitingForUser"] boolValue]) full[@"waitingQuestion"] = [NSNull null];
    if (DPSignalsOff(full)) {
        // Give the row back Dia's own selection flag, in case the done check turned it off.
        NSView *row = DPSignalWants[tabID] ? DPTabRowByID(tabID, NULL) : nil;
        if (row) DPFixSelectedFlag(row, DPRowSignalsNow(row), NO);
        [DPSignalWants removeObjectForKey:tabID];
        return;
    }
    NSString *c = [content isKindOfClass:NSString.class] ? content : DPSignalWants[tabID][@"content"];
    // endWithGroup: the entry ends when the row leaves its group, such as when the user removes the agent group.
    DPSignalWants[tabID] = @{ @"set": full, @"content": c ?: [NSNull null], @"endWithGroup": @(endWithGroup) };
    if (!DPSignalTimer) {
        DPSignalTimer = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) { DPSignalsTick(); }];
        [NSRunLoop.mainRunLoop addTimer:DPSignalTimer forMode:NSRunLoopCommonModes];
    }
}

// ---------- the agent's cursor on the page ----------
// Dia's own in-page cursor for its browser-use agent is ContentPane.BrowserUseWebCursorView. Dia feeds it
// from a BrowserUsePageInteraction that only Dia's own agent run makes, through Swift calls with no
// symbols. The view has no usable Objective-C initializer: -initWithFrame: traps (measured in the lab,
// 2026-12-24). So the core draws its own cursor with Dia's own artwork, the hand images
// BrowserUseHand/Pointing, /Pressing and /Typing from BoostBrowser_SharedAssets.bundle. The cursor is a
// view over the tab's web view. Its hitTest: returns nil, so it never takes a click, a scroll or a hover.
static NSView *DPFindViewBySuffix(NSView *root, NSString *suffix) {
    NSMutableArray *queue = [NSMutableArray arrayWithObject:root];
    while (queue.count) {
        NSView *v = queue.firstObject; [queue removeObjectAtIndex:0];
        if ([NSStringFromClass(v.class) hasSuffix:suffix]) return v;
        [queue addObjectsFromArray:v.subviews];
    }
    return nil;
}
// The web view host of a tab, when a user window shows that tab now. Nil otherwise.
static NSView *DPShownWebHost(NSString *tabID) {
    NSWindow *agent = DPAgentWindow();
    for (id sw in [NSApp valueForKey:@"appleScriptWindows"]) {
        NSString *wid = [sw valueForKey:@"windowId"];
        if (agent && [agent.identifier isEqual:wid]) continue;
        BOOL hit = NO;
        for (id t in [[sw valueForKey:@"activeProfile"] valueForKey:@"appleScriptTabs"]) if ([[t valueForKey:@"tabId"] isEqual:tabID] && [[t valueForKey:@"isFocused"] boolValue]) hit = YES;
        if (!hit) continue;
        for (NSWindow *w in NSApp.windows) if ([w.identifier isEqual:wid] && w.contentView) return DPFindViewBySuffix(w.contentView, @"WebContentsPaneHostView");
    }
    return nil;
}
static NSImage *DPHandImage(NSString *name) {
    static NSBundle *b;
    if (!b) b = [NSBundle bundleWithPath:[NSBundle.mainBundle.resourcePath stringByAppendingPathComponent:@"BoostBrowser_SharedAssets.bundle"]];
    return [b imageForResource:[@"BrowserUseHand/" stringByAppendingString:name]];
}
static NSView *DPNoHit(NSView *self, SEL _cmd, NSPoint p) { return nil; }
static BOOL DPYes(NSView *self, SEL _cmd) { return YES; }
// A plain view class that takes no mouse event. Made once per Dia run; a reloaded core points it at its own code.
static Class DPPageCursorClass(void) {
    Class c = objc_getClass("DPBridgePageCursorView");
    if (!c) { c = objc_allocateClassPair(NSView.class, "DPBridgePageCursorView", 0); objc_registerClassPair(c); }
    class_replaceMethod(c, @selector(hitTest:), (IMP)DPNoHit, "@@:{CGPoint=dd}");
    class_replaceMethod(c, @selector(isFlipped), (IMP)DPYes, "c@:");
    return c;
}
static const void *DPCursorViewKey = &DPCursorViewKey;
static const CGFloat DPHandSize = 79.5, DPHotX = 26, DPHotY = 9;  // the fingertip, from the image's top left
// The Typing frames show a fist with its knuckles down at about (42, 24), not the pointing fingertip.
// While those frames show, the anchor moves there, so the knuckles sit on the field (measured from the artwork).
static const CGFloat DPTypeHotX = 42, DPTypeHotY = 24;
static NSMutableDictionary<NSString *, NSDictionary *> *DPPageCursors;  // Dia tab id -> {x, y, action, at}
static NSTimer *DPPageCursorTimer;
static double DPPageCursorIdle = 8;  // seconds without a call, then the cursor goes away

// The cursor view holds one container layer of our own (AppKit owns the view's backing layer).
// The view is flipped, so AppKit already makes y count from the top, like the page: the container and the
// image need no flip of their own (measured on the window server's pixels with winshot; render showed it wrong).
static CALayer *DPHandLayer(NSView *cv) { return [cv.layer.sublayers.firstObject sublayers].firstObject; }
// A CGImage at 2x, upright. renderInContext: draws a CGImage (an NSImage layer-contents object it may not).
static id DPHandContents(NSImage *img) {
    if (!img) return nil;
    size_t w = (size_t)(img.size.width * 2), h = (size_t)(img.size.height * 2);
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef g = CGBitmapContextCreate(NULL, w, h, 8, 0, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
    NSRect r = NSMakeRect(0, 0, w, h);
    CGContextDrawImage(g, r, [img CGImageForProposedRect:&r context:nil hints:nil]);
    CGImageRef out = CGBitmapContextCreateImage(g);
    CGContextRelease(g); CGColorSpaceRelease(cs);
    return CFBridgingRelease(out);
}
// Shows the sprite frame `i` of `n` from a strip image (Pressing has 3 frames, Typing 20).
static void DPHandSprite(CALayer *hand, NSString *name, int frames, double seconds) {
    NSImage *img = DPHandImage(name);
    if (!img) return;
    BOOL typing = [name isEqualToString:@"Typing"];
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    hand.contents = DPHandContents(img);
    hand.contentsRect = CGRectMake(0, 0, 1.0 / frames, 1);
    if (typing) hand.anchorPoint = CGPointMake(DPTypeHotX / DPHandSize, DPTypeHotY / DPHandSize);
    [CATransaction commit];
    CAKeyframeAnimation *a = [CAKeyframeAnimation animationWithKeyPath:@"contentsRect"];
    NSMutableArray *v = [NSMutableArray array];
    for (int i = 0; i < frames; i++) [v addObject:[NSValue valueWithRect:NSMakeRect((CGFloat)i / frames, 0, 1.0 / frames, 1)]];
    [v addObject:v.firstObject];
    a.values = v; a.calculationMode = kCAAnimationDiscrete; a.duration = seconds;
    [hand addAnimation:a forKey:@"sprite"];
    CAKeyframeAnimation *s = [CAKeyframeAnimation animationWithKeyPath:@"transform.scale"];
    s.values = @[ @1, @0.88, @1 ]; s.duration = MIN(seconds, 0.3);
    [hand addAnimation:s forKey:@"press"];
    DPAfter(seconds, ^{
        [CATransaction begin]; [CATransaction setDisableActions:YES];
        hand.contents = DPHandContents(DPHandImage(@"Pointing")); hand.contentsRect = CGRectMake(0, 0, 1, 1);
        hand.anchorPoint = CGPointMake(DPHotX / DPHandSize, DPHotY / DPHandSize);
        [CATransaction commit];
    });
}
// Puts the cursor over the shown web view of a tab and flies it to (x, y), or takes it away (want = nil).
// Returns the flight time in seconds, or -1 when the tab is not shown.
static double DPPageCursorShow(NSString *tabID, NSDictionary *want, BOOL animate) {
    NSView *host = DPShownWebHost(tabID);
    if (!host) return -1;
    NSView *cv = objc_getAssociatedObject(host, DPCursorViewKey);
    if (!want) { [cv removeFromSuperview]; objc_setAssociatedObject(host, DPCursorViewKey, nil, OBJC_ASSOCIATION_RETAIN); return 0; }
    BOOL fresh = !cv || !cv.superview;
    if (fresh) {
        cv = [[DPPageCursorClass() alloc] initWithFrame:host.frame];
        cv.wantsLayer = YES;
        cv.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
        CALayer *box = [CALayer layer];
        box.frame = cv.layer.bounds;
        box.autoresizingMask = kCALayerWidthSizable | kCALayerHeightSizable;
        [cv.layer addSublayer:box];
        CALayer *hand = [CALayer layer];
        hand.bounds = CGRectMake(0, 0, DPHandSize, DPHandSize);
        hand.anchorPoint = CGPointMake(DPHotX / DPHandSize, DPHotY / DPHandSize);
        hand.contents = DPHandContents(DPHandImage(@"Pointing"));
        hand.contentsScale = 2;
        hand.shadowOpacity = 0.18; hand.shadowRadius = 3; hand.shadowOffset = CGSizeMake(0, -1);
        [box addSublayer:hand];
        [host.superview addSubview:cv positioned:NSWindowAbove relativeTo:host];
        objc_setAssociatedObject(host, DPCursorViewKey, cv, OBJC_ASSOCIATION_RETAIN);
    }
    if (!NSEqualRects(cv.frame, host.frame)) cv.frame = host.frame;
    CALayer *hand = DPHandLayer(cv);
    CGPoint to = CGPointMake([want[@"x"] doubleValue], [want[@"y"] doubleValue]), from = hand.position;
    double dist = hypot(to.x - from.x, to.y - from.y), secs = fresh || !animate ? 0 : MIN(0.6, MAX(0.25, dist / 1400));
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    hand.position = to;
    [CATransaction commit];
    if (fresh) {
        CABasicAnimation *f = [CABasicAnimation animationWithKeyPath:@"opacity"]; f.fromValue = @0; f.toValue = @1; f.duration = 0.2;
        [hand addAnimation:f forKey:@"fade"];
    } else if (secs > 0) {
        // A gentle arc, like Dia's own cursor flight: the control point sits off the straight line.
        CGMutablePathRef path = CGPathCreateMutable();
        CGPathMoveToPoint(path, NULL, from.x, from.y);
        CGPoint mid = CGPointMake((from.x + to.x) / 2 - (to.y - from.y) * 0.18, (from.y + to.y) / 2 + (to.x - from.x) * 0.18);
        CGPathAddQuadCurveToPoint(path, NULL, mid.x, mid.y, to.x, to.y);
        CAKeyframeAnimation *a = [CAKeyframeAnimation animationWithKeyPath:@"position"];
        a.path = path; a.duration = secs; a.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [hand addAnimation:a forKey:@"flight"];
        CGPathRelease(path);
    }
    NSString *action = want[@"action"];
    if ([action isEqualToString:@"click"]) DPAfter(secs, ^{ DPHandSprite(hand, @"Pressing", 3, 0.3); });
    if ([action isEqualToString:@"type"]) DPAfter(secs, ^{ DPHandSprite(hand, @"Typing", 20, 1.0); });
    return secs;
}
// Twice a second: put the cursor on a tab the user opens while it is live, take it off a tab the user
// leaves, and end a cursor after DPPageCursorIdle seconds without a call.
static void DPPageCursorTick(void) {
    for (NSString *tabID in DPPageCursors.allKeys) {
        NSDictionary *want = DPPageCursors[tabID];
        NSView *host = DPShownWebHost(tabID);
        NSView *cv = host ? objc_getAssociatedObject(host, DPCursorViewKey) : nil;
        if (-[want[@"at"] timeIntervalSinceNow] > DPPageCursorIdle) { DPPageCursorShow(tabID, nil, NO); [DPPageCursors removeObjectForKey:tabID]; continue; }
        if (host && !cv.superview) DPPageCursorShow(tabID, @{ @"x": want[@"x"], @"y": want[@"y"] }, NO);
    }
    // A cursor view whose tab the window no longer shows: the web host changed, so drop views without a live entry.
    if (!DPPageCursors.count) { [DPPageCursorTimer invalidate]; DPPageCursorTimer = nil; }
}

static void DPLabViewTree(NSView *v, int depth, NSMutableArray *out) {
    if (out.count > 200) return;
    NSString *layerInfo = v.layer ? [NSString stringWithFormat:@" layer=%@ sub=%lu contents=%d", NSStringFromClass(v.layer.class), (unsigned long)v.layer.sublayers.count, v.layer.contents != nil] : @"";
    [out addObject:[NSString stringWithFormat:@"%*s%@ %@ hidden=%d alpha=%.2f%@", depth * 2, "", NSStringFromClass(v.class), NSStringFromRect(v.frame), v.hidden, v.alphaValue, layerInfo]];
    for (CALayer *l in v.layer.sublayers) if (![v.subviews containsObject:(id)l.delegate]) [out addObject:[NSString stringWithFormat:@"%*s  ~layer %@ %@ hidden=%d opacity=%.2f contents=%d anims=%@", depth * 2, "", NSStringFromClass(l.class), NSStringFromRect(NSRectFromCGRect(l.frame)), l.hidden, l.opacity, l.contents != nil, [l.animationKeys componentsJoinedByString:@","] ?: @""]];
    for (NSView *sv in v.subviews) DPLabViewTree(sv, depth + 1, out);
}


// Length of a mangled name that may hold symbolic references (1-0x17: 4-byte relative, 0x18-0x1f: 8-byte absolute).
static size_t DPMangledLen(const uint8_t *m) { size_t i = 0; while (m[i]) { if (m[i] <= 0x17) i += 5; else if (m[i] <= 0x1f) i += 9; else i++; } return i; }
typedef struct { const char *data; size_t length; } DPTypeNamePair;
static NSString *DPTypeName(const void *meta) {
    DPTypeNamePair (*f)(const void *, bool) = dlsym(RTLD_DEFAULT, "swift_getTypeName");
    if (!meta || !f) return @"?";
    DPTypeNamePair p = f(meta, true);
    return [[NSString alloc] initWithBytes:p.data length:p.length encoding:NSUTF8StringEncoding] ?: @"?";
}
// The metadata of a stored field's type, for a struct (generic arguments, if any, follow the descriptor pointer).
static const void *DPFieldTypeMeta(const void *meta, NSString *field) {
    if (!meta) return NULL;
    // A struct (kind 0x200) or enum (0x201) has its descriptor at word 1; a Swift class (kind is an isa pointer) at byte 0x40.
    BOOL isClass = *(uintptr_t *)meta > 0x7FF;
    if (!isClass && *(uintptr_t *)meta != 0x200 && *(uintptr_t *)meta != 0x201) return NULL;  // a struct, or an enum (a case gives its payload type)
    const uint8_t *desc = isClass ? *(const uint8_t **)((const uint8_t *)meta + 0x40) : ((const uint8_t **)meta)[1], *fd = desc ? DPRel(desc + 16) : NULL;
    if (!fd) return NULL;
    uint16_t recSize = *(const uint16_t *)(fd + 10); uint32_t nrec = *(const uint32_t *)(fd + 12);
    const void *(*get)(const char *, size_t, const void *, const void *const *) = dlsym(RTLD_DEFAULT, "swift_getTypeByMangledNameInContext");
    for (uint32_t i = 0; i < nrec; i++) {
        const uint8_t *rec = fd + 16 + i * recSize;
        const char *name = DPRel(rec + 8); const uint8_t *type = DPRel(rec + 4);
        if (name && type && [@(name) isEqualToString:field]) return get((const char *)type, DPMangledLen(type), desc, isClass ? NULL : (const void *const *)((const void **)meta + 2));
    }
    return NULL;
}
// The metadata of a stored field's type in a non-generic Swift class (descriptor at metadata+0x40).
static const void *DPClassFieldMeta(Class cls, NSString *field) {
    if (!cls) return NULL;
    const uint8_t *desc = *(const uint8_t **)((uint8_t *)(__bridge void *)cls + 0x40), *fd = desc ? DPRel(desc + 16) : NULL;
    if (!fd) return NULL;
    uint16_t recSize = *(const uint16_t *)(fd + 10); uint32_t nrec = *(const uint32_t *)(fd + 12);
    const void *(*get)(const char *, size_t, const void *, const void *const *) = dlsym(RTLD_DEFAULT, "swift_getTypeByMangledNameInContext");
    for (uint32_t i = 0; i < nrec; i++) {
        const uint8_t *rec = fd + 16 + i * recSize;
        const char *name = DPRel(rec + 8); const uint8_t *type = DPRel(rec + 4);
        if (name && type && [@(name) isEqualToString:field]) return get((const char *)type, DPMangledLen(type), desc, NULL);
    }
    return NULL;
}
static NSDictionary *DPTypeInfo(const void *meta) {
    if (!meta) return @{ @"type": @"nil" };
    NSMutableDictionary *out = [@{ @"type": DPTypeName(meta), @"kind": [NSString stringWithFormat:@"0x%lx", *(uintptr_t *)meta], @"size": @(DPSwiftSize(meta)) } mutableCopy];
    if (*(uintptr_t *)meta == 0x200) {
        NSDictionary *f = DPSwiftStructFields(meta); NSMutableArray *fs = [NSMutableArray array];
        for (NSString *k in f) [fs addObject:[NSString stringWithFormat:@"%@ @%@ %@ size=%zu", k, f[k][0], DPTypeName(DPFieldTypeMeta(meta, k)), DPSwiftSize(DPFieldTypeMeta(meta, k))]];
        out[@"fields"] = [fs sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) { NSInteger x = [[a componentsSeparatedByString:@"@"][1] integerValue], y = [[b componentsSeparatedByString:@"@"][1] integerValue]; return x < y ? NSOrderedAscending : x > y ? NSOrderedDescending : NSOrderedSame; }];
    } else if (*(uintptr_t *)meta == 0x201) {  // an enum: its case names, payload cases first
        const uint8_t *desc = ((const uint8_t **)meta)[1], *fd = DPRel(desc + 16);
        NSMutableArray *cs = [NSMutableArray array];
        if (fd) { uint16_t rs = *(const uint16_t *)(fd + 10); uint32_t nr = *(const uint32_t *)(fd + 12);
            for (uint32_t k = 0; k < nr; k++) { const char *nm = DPRel(fd + 16 + k * rs + 8); [cs addObject:nm ? @(nm) : @"?"]; } }
        out[@"cases"] = cs;
    }
    return out;
}

// ---------- Layout probes ----------
// Dia is closed source and updates often, so its private Swift fields move between releases. The core
// never trusts a fixed offset or a version number. Each feature names the fields it needs by owner type,
// field name and exact Swift type. The core finds each field in Swift's reflection metadata, checks its
// type, and caches the offset. Where the core builds or decodes a value by hand (an enum tag, a nested
// struct), it also needs that type's layout to match the layout it was tested on (DPLayoutFingerprints).
// A feature with any miss turns off alone, with an error that names the miss. "capabilities" lists all.
#define DPMA @"@Swift.MainActor @Sendable "
static const void *DPOwnerMeta(NSString *owner) {
    const void *ctl = DPSwiftMetadata("20WindowBrowserContext06WindowbC10ControllerC");
    if ([owner isEqualToString:@"Q"]) return DPFieldTypeMeta(ctl, @"tabQueryUtilities");
    if ([owner isEqualToString:@"S"]) return DPFieldTypeMeta(ctl, @"tabStoreUtilities");
    NSString *m = @{ @"W": @"18WindowTabUtilitiesAAV", @"T": @"9TabModels0A5ModelV", @"P": @"9TabModels19TabContentPaneModelV",
                     @"O": @"18WindowTabUtilities18TabCreationOptionsV",
                     @"C": @"18WindowTabUtilities18TabCreationOptionsV22ContentCreationOptionsV",
                     @"U": @"18WindowTabUtilities18TabCreationOptionsV22ContentCreationOptionsV18InitializationTypeO27URLInitializationParametersV" }[owner];
    return m ? DPSwiftMetadata(m.UTF8String) : NULL;
}
// Owner.field -> the exact Swift type the core's code was written for.
static NSDictionary<NSString *, NSString *> *DPFieldSpecs(void) {
    NSString *tabID = @"ARCFoundationBase.Identifier<TabModels.TabModel>", *done = @"Swift.Optional<@Swift.MainActor @Sendable (Swift.Optional<WindowTabUtilities.CloseContentResult>) -> ()>";
    return @{
        @"Q._tab": [NSString stringWithFormat:@"%@(%@) -> Swift.Optional<TabModels.TabModel>", DPMA, tabID],
        @"Q._windowItemIDsAcrossSpaces": DPMA @"(ADKModels.WindowID) -> OrderedCollections.OrderedSet<TabModels.TabItem.ID>",
        @"Q._softDeletedWindowIDs": DPMA @"() -> Swift.Array<ADKModels.WindowID>",
        @"S._createTab": DPMA @"(TabModels.TabModel, TabModels.TabStoreUtilities.InsertionLocation) -> ()",
        @"S._moveItems": DPMA @"(OrderedCollections.OrderedSet<TabModels.TabItem.ID>, TabModels.TabStoreUtilities.InsertionLocation, TabModels.TabStoreUtilities.MoveIndexingStyle) -> Swift.Bool",
        @"S._moveContent": [NSString stringWithFormat:@"%@(ContentPaneModels.ContentPaneID, %@, TabModels.InsertionPosition) -> Swift.Bool", DPMA, tabID],
        @"S._restoreWindow": DPMA @"(ADKModels.WindowID) -> Swift.Bool",
        @"S._processPendingMutationsSynchronously": DPMA @"() -> ()",
        @"W._createTab": DPMA @"(WindowTabUtilities.TabCreationOptions) -> ()",
        @"W._closeTabs": [NSString stringWithFormat:@"%@(OrderedCollections.OrderedSet<%@>, WindowTabUtilities.TabRemovalBehavior, Swift.Bool, Swift.Bool, Swift.String, Swift.Optional<WindowTabUtilities.ClosedTabFlightScope>, %@) -> ()", DPMA, tabID, done],
        @"W._closeUncontainedTabContents": [NSString stringWithFormat:@"%@(OrderedCollections.OrderedSet<%@>, %@) -> ()", DPMA, tabID, done],
        @"W._closeContentPanes": [NSString stringWithFormat:@"%@(OrderedCollections.OrderedSet<ContentPaneModels.ContentPaneID>, WindowTabUtilities.TabRemovalBehavior, Swift.Bool, Swift.Bool, Swift.String, AnalyticsClient.ContentPaneCloseSource, %@) -> ()", DPMA, done],
        @"W._dismissTab": [NSString stringWithFormat:@"%@(%@) -> ()", DPMA, tabID],
        @"W._selectTab": [NSString stringWithFormat:@"%@(%@) -> ()", DPMA, tabID],
        @"W._revealTabInCompactGroup": [NSString stringWithFormat:@"%@(%@) -> ()", DPMA, tabID],
        @"T.id": tabID,
        @"T.contents": @"IdentifiedCollections.IdentifiedArray<ContentPaneModels.ContentPaneID, TabModels.TabContentPaneModel>",
        @"P.id": @"ContentPaneModels.ContentPaneID",
        @"P.tabSessionID": @"Swift.Optional<ADKModels.TabSessionID>",
        @"O.tabID": [NSString stringWithFormat:@"Swift.Optional<%@>", tabID],
        @"O.contents": @"Swift.Array<WindowTabUtilities.TabCreationOptions.ContentCreationOptions>",
        @"O.selectionOptions": @"Swift.Optional<WindowTabUtilities.TabCreationOptions.TabCreationSelectionBehavior>",
        @"O.location": @"Swift.Optional<TabModels.TabStoreUtilities.InsertionLocation>",
        @"O.activateWindow": @"Swift.Bool", @"O.skipSidebarUpsellDialog": @"Swift.Bool", @"O.suppressBackgroundTabToast": @"Swift.Bool",
        @"C.contentPaneID": @"Swift.Optional<ContentPaneModels.ContentPaneID>",
        @"C.initializationType": @"WindowTabUtilities.TabCreationOptions.ContentCreationOptions.InitializationType",
        @"C.startsMinimized": @"Swift.Bool",
        @"U.url": @"Foundation.URL", @"U.downloadStatus": @"ContentPaneModels.DownloadStatus", @"U.forceAllowAutoplay": @"Swift.Bool",
    };
}
// A type's layout as text: name, size, and (to a depth) its fields, an Optional's payload, or an enum's cases in order.
static NSString *DPLayoutText(const void *meta, int depth) {
    if (!meta) return @"nil";
    uintptr_t kind = *(uintptr_t *)meta;
    NSMutableString *s = [NSMutableString stringWithFormat:@"%@/%zu", DPTypeName(meta), DPSwiftSize(meta)];
    if (depth <= 0) return s;
    if (kind == 0x200) {
        NSDictionary *f = DPSwiftStructFields(meta);
        for (NSString *k in [f.allKeys sortedArrayUsingSelector:@selector(compare:)]) [s appendFormat:@"{%@@%@:%@}", k, f[k][0], DPLayoutText(DPFieldTypeMeta(meta, k), depth - 1)];
    } else if (kind == 0x202) [s appendFormat:@"?(%@)", DPLayoutText(((const void **)meta)[2], depth - 1)];
    else if (kind == 0x201) {  // cases in order (payload cases first), with each payload layout
        NSMutableArray *cs = [NSMutableArray array];
        for (NSString *c in DPTypeInfo(meta)[@"cases"]) { const void *pm = DPFieldTypeMeta(meta, c); [cs addObject:pm ? [NSString stringWithFormat:@"%@:%@", c, DPLayoutText(pm, depth - 1)] : c]; }
        [s appendFormat:@"[%@]", [cs componentsJoinedByString:@","]];
    }
    return s;
}
static NSString *DPLayoutHash(NSString *s) {
    uint64_t h = 1469598103934665603ULL;
    for (const char *p = s.UTF8String; *p; p++) h = (h ^ (uint8_t)*p) * 1099511628211ULL;
    return [NSString stringWithFormat:@"%016llx", h];
}
// The metadata of a layout key: "Owner.field" (that field's type), "Owner" (the whole type), or a mangled name.
static const void *DPLayoutMeta(NSString *key) {
    NSArray *p = [key componentsSeparatedByString:@"."];
    if (p.count == 2) return DPFieldTypeMeta(DPOwnerMeta(p[0]), p[1]);
    return key.length == 1 ? DPOwnerMeta(key) : DPSwiftMetadata(key.UTF8String);
}
// The layouts the core was tested on, as hashes of DPLayoutText at depth 4. After a Dia update changes one,
// test the features that use it in the lab Dia, then record the new hash from "capabilities".
static NSDictionary<NSString *, NSString *> *DPLayoutFingerprints(void) {
    return @{
        // Recorded on Dia 1.63.0 (build 94068), 2026-12-25.
        @"15AnalyticsClient22ContentPaneCloseSourceO": @"509a0fa864abb844",
        @"18WindowTabUtilities18TabRemovalBehaviorO": @"a38a78d28078b1b5",
        @"9TabModels17InsertionPositionO": @"13ad28129364f1ad",
        @"C.initializationType": @"c8a7853591fdcbc3",
        @"O.location": @"4f8592b615d36fd7",
        @"O.selectionOptions": @"48e26bd4b826ee6f",
        @"P": @"8edf3d62de1eb3d1",
        @"P.tabSessionID": @"c64e0ddd719df71c",
        @"T": @"5a99436c4e822dbc",
        @"T.contents": @"9050416eb854e244",
        @"T.id": @"1eafcafd53c52782",
        @"U.downloadStatus": @"6172ccbcc672d4f9",
    };
}
static NSMutableDictionary *DPProbeCache;  // key -> offset (NSNumber), YES for a layout match, or the miss (NSString)
static id DPProbe(NSString *key) {
    if (!DPProbeCache) DPProbeCache = [NSMutableDictionary dictionary];
    if (DPProbeCache[key]) return DPProbeCache[key];
    id r;
    if ([key hasPrefix:@"#"]) {
        NSString *k = [key substringFromIndex:1], *want = DPLayoutFingerprints()[k];
        const void *m = DPLayoutMeta(k);
        NSString *got = m ? DPLayoutHash(DPLayoutText(m, 4)) : nil;
        r = !m ? [NSString stringWithFormat:@"%@: type not found", k] : ![got isEqualToString:want] ? [NSString stringWithFormat:@"%@: layout changed", k] : @YES;
    } else {
        NSArray *p = [key componentsSeparatedByString:@"."];
        NSString *want = DPFieldSpecs()[key];
        const void *meta = p.count == 2 ? DPOwnerMeta(p[0]) : NULL;
        NSArray *f = meta ? DPSwiftStructFields(meta)[p[1]] : nil;
        NSString *got = f ? DPTypeName(DPFieldTypeMeta(meta, p[1])) : nil;
        r = !want ? [NSString stringWithFormat:@"%@: no spec", key] : !meta ? [NSString stringWithFormat:@"%@: type not found", p[0]]
          : !f ? [NSString stringWithFormat:@"%@: field not found", key] : ![got isEqualToString:want] ? [NSString stringWithFormat:@"%@: type is now %@", key, got] : f[0];
    }
    DPProbeCache[key] = r;
    return r;
}
// The offset of a probed field. Call it only after DPFeature said yes for a feature that lists the field.
static long DPOff(NSString *key) { id r = DPProbe(key); return [r isKindOfClass:NSNumber.class] ? [r longValue] : -1; }
// Each feature and the fields ("Owner.field") and layouts ("#key") it needs.
static NSDictionary<NSString *, NSArray *> *DPFeatureSpecs(void) {
    return @{
        @"findtab": @[ @"Q._tab", @"T.id", @"T.contents", @"P.id", @"P.tabSessionID", @"#T.contents", @"#P.tabSessionID", @"#T.id" ],
        @"bgtab": @[ @"+findtab", @"W._createTab", @"O.tabID", @"O.contents", @"O.selectionOptions", @"O.location", @"O.activateWindow", @"O.skipSidebarUpsellDialog",
                     @"O.suppressBackgroundTabToast", @"C.contentPaneID", @"C.initializationType", @"C.startsMinimized", @"U.url", @"U.downloadStatus",
                     @"U.forceAllowAutoplay", @"#O.location", @"#O.selectionOptions", @"#C.initializationType", @"#U.downloadStatus" ],
        @"dismisstab": @[ @"+findtab", @"W._dismissTab" ],
        @"closepanes": @[ @"+findtab", @"W._closeContentPanes", @"#18WindowTabUtilities18TabRemovalBehaviorO", @"#15AnalyticsClient22ContentPaneCloseSourceO" ],
        @"movecontent": @[ @"+findtab", @"S._moveContent", @"W._closeTabs", @"#9TabModels17InsertionPositionO", @"#18WindowTabUtilities18TabRemovalBehaviorO" ],
        @"flushtabs": @[ @"+findtab", @"S._processPendingMutationsSynchronously" ],
        // Lab only: these build or read whole values by hand, so they need the whole layouts.
        @"lab.createtab": @[ @"S._createTab", @"#T", @"#P" ],
        @"lab.moveitems": @[ @"S._moveItems", @"#O.location" ],
        @"lab.storewindows": @[ @"Q._softDeletedWindowIDs", @"Q._windowItemIDsAcrossSpaces", @"S._restoreWindow" ],
        @"lab.closeuncontained": @[ @"W._closeUncontainedTabContents" ],
        @"lab.selecttab": @[ @"W._selectTab", @"W._revealTabInCompactGroup" ],
    };
}
static BOOL DPFeature(NSString *name, NSString **err);
// YES when every field and layout of the feature probes clean; else NO, with the misses in *err.
static BOOL DPFeature(NSString *name, NSString **err) {
    NSMutableArray *miss = [NSMutableArray array];
    for (NSString *k in DPFeatureSpecs()[name] ?: @[ @"no such feature" ]) {
        if ([k hasPrefix:@"+"]) { NSString *e = nil; if (!DPFeature([k substringFromIndex:1], &e)) [miss addObject:[@"needs " stringByAppendingString:[k substringFromIndex:1]]]; continue; }
        id r = DPProbe(k); if ([r isKindOfClass:NSString.class]) [miss addObject:r];
    }
    if (!miss.count) return YES;
    if (err) *err = [NSString stringWithFormat:@"%@ is off in this Dia (%@): %@", name, NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"?", [miss componentsJoinedByString:@"; "]];
    return NO;
}
// The function and context of a probed closure field (Owner.field) in the struct at base; NULL when it is missing.
static void *DPFnAt(uint8_t *base, NSString *key) { long o = DPOff(key); return o < 0 ? NULL : (void *)DPLabWord(base + o); }
static void *DPCtxAt(uint8_t *base, NSString *key) { long o = DPOff(key); return o < 0 ? NULL : (void *)DPLabWord(base + o + 8); }
static NSString *DPLabSwiftStr(uint64_t w0, uint64_t w1);
// Feature findtab: a copy of a TabModel from TabQueryUtilities._tab. YES when the controller holds the tab; the
// caller then owns the copy in model (at least DPSwiftSize of TabModel bytes) and destroys it.
static BOOL DPQueryTab(uint8_t *q, NSString *tabID, uint8_t *model) {
    typedef void (*TabFn)(__attribute__((swift_indirect_result)) void *, uint64_t, uint64_t, __attribute__((swift_context)) void *) __attribute__((swiftcall));
    TabFn fn = (TabFn)DPFnAt(q, @"Q._tab");
    if (!fn || ![tabID isKindOfClass:NSString.class]) return NO;
    DPSwiftStr t = DPSwiftString(tabID);
    fn(model, t.a, t.b, DPCtxAt(q, @"Q._tab"));
    return DPLabWord(model + DPOff(@"T.id") + 8) != 0;  // Optional<TabModel>: a non-empty id string means .some
}
// The content panes of a TabModel copy. contents is an IdentifiedArray: its values array is at +40, with the
// count at +16 and the elements from +32 (the #T.contents layout fixes this).
static uint8_t *DPTabPanes(uint8_t *model, long *n) {
    uint8_t *vals = (uint8_t *)DPLabWord(model + DPOff(@"T.contents") + 40);
    *n = vals ? (long)DPLabWord(vals + 16) : 0;
    return vals ? vals + 32 : NULL;
}
static NSString *DPPaneID(uint8_t *pn) { long o = DPOff(@"P.id"); return DPLabSwiftStr(DPLabWord(pn + o), DPLabWord(pn + o + 8)); }
// A pane's tabSessionID (the Chromium tab id): Optional<TabSessionID>, the Int64 then the tag (0 = .some).
static BOOL DPPaneSession(uint8_t *pn, uint64_t *sid) {
    long o = DPOff(@"P.tabSessionID"); uint8_t tag = 1;
    DPLabRead(pn + o + 8, &tag, 1);
    if (tag != 0) return NO;
    *sid = DPLabWord(pn + o);
    return YES;
}
static void DPDestroyTab(uint8_t *model) { const void *m = DPOwnerMeta(@"T"); ((void (*)(void *, const void *))DPVWT(m, 1))(model, m); }
static NSDictionary *DPCapabilities(BOOL withLayouts) {
    NSMutableDictionary *feat = [NSMutableDictionary dictionary], *lay = [NSMutableDictionary dictionary];
    for (NSString *f in DPFeatureSpecs()) { NSString *e = nil; feat[f] = DPFeature(f, &e) ? @YES : e; }
    if (withLayouts) {
        NSMutableSet *keys = [NSMutableSet set];
        for (NSArray *l in DPFeatureSpecs().allValues) for (NSString *k in l) if ([k hasPrefix:@"#"]) [keys addObject:[k substringFromIndex:1]];
        for (NSString *k in keys) { const void *m = DPLayoutMeta(k); lay[k] = m ? DPLayoutHash(DPLayoutText(m, 4)) : @"type not found"; }
    }
    NSMutableDictionary *out = [@{ @"dia": NSBundle.mainBundle.infoDictionary[@"CFBundleShortVersionString"] ?: @"?",
                                   @"diaBuild": NSBundle.mainBundle.infoDictionary[@"CFBundleVersion"] ?: @"?", @"features": feat } mutableCopy];
    if (withLayouts) out[@"layouts"] = lay;
    return out;
}

// Test-lab: Dia's ApplicationController, reached through the scripting tab delegate (AppleScriptController.delegate).
static id DPLabRoot(NSString *root, NSString *tab);
static id DPLabAppController(void) {
    id tab = nil;
    for (id x in [NSApp valueForKey:@"appleScriptWindows"]) for (id q in [x valueForKey:@"appleScriptProfiles"]) for (id y in [q valueForKey:@"appleScriptTabs"]) if (!tab) tab = y;
    if (!tab) return nil;
    return DPLabStep(DPLabRoot(@"tabdelegate", [tab valueForKey:@"tabId"]), @"delegate");
}
// The Dia tab and content pane that hold a Chromium tab. A content pane's tabSessionID is the Chromium tab id
// (measured in lab2, 2026-12-24: 4 of 4 tabs, in the shown space, woken in a hidden space, and new in a hidden space).
// It asks each window's WindowBrowserContextControllers (one per profile) for every tab that Dia's scripting
// model lists in any space of that window, drawn or not, with TabQueryUtilities._tab. It reads typed fields
// only (pane id at +0, tabSessionID at +104 with its tag at +112) and destroys each TabModel copy it gets.
static NSString *DPLabSwiftStr(uint64_t w0, uint64_t w1);
static NSDictionary *DPDiaTabForSession(uint64_t session, NSString **err) {
    const void *tabMeta = DPSwiftMetadata("9TabModels0A5ModelV"), *paneMeta = DPSwiftMetadata("9TabModels19TabContentPaneModelV");
    if (!tabMeta || !paneMeta || DPSwiftSize(tabMeta) > 1024) { *err = @"missing type metadata"; return nil; }
    if (!DPFeature(@"findtab", err)) return nil;
    size_t stride = *(size_t *)((uint8_t *)((void **)paneMeta)[-1] + 0x48);
    void (*destroy)(void *, const void *) = DPVWT(tabMeta, 1);
    for (id sw in [NSApp valueForKey:@"appleScriptWindows"]) {
        NSWindow *w = DPWindowWithID([sw valueForKey:@"windowId"]);
        id ctls = w ? DPLabStep(DPLabStep(DPLabStep(w.windowController, @"viewModel"), @"delegate"), @"!windowBrowserContextControllers") : nil;
        if (!ctls) continue;
        NSMutableOrderedSet *ids = [NSMutableOrderedSet orderedSet];
        for (id prof in [sw valueForKey:@"appleScriptProfiles"]) for (id t in [prof valueForKey:@"appleScriptTabs"]) {
            id tid = [t valueForKey:@"tabId"];
            if ([tid isKindOfClass:NSString.class]) [ids addObject:tid];
        }
        for (int i = 0; i < 8 && ids.count; i++) {
            id c = DPLabStep(ctls, [NSString stringWithFormat:@"{%d", i]);
            Ivar qv = c ? class_getInstanceVariable(object_getClass(c), "tabQueryUtilities") : NULL;
            if (!qv) continue;
            uint8_t *q = (uint8_t *)(__bridge void *)c + ivar_getOffset(qv);
            // A copy: ids.array is a live view of ids, and the loop removes ids (measured: an exception with 140 tabs).
            for (NSString *tid in [ids.array copy]) {
                uint8_t model[1024] = { 0 };
                if (!DPQueryTab(q, tid, model)) continue;  // .none: this controller does not hold the tab
                [ids removeObject:tid];
                NSString *hit = nil; long n = 0;
                uint8_t *panes = DPTabPanes(model, &n);
                for (long k = 0; k < n && k < 16 && !hit; k++) {
                    uint64_t sid = 0;
                    if (DPPaneSession(panes + stride * k, &sid) && sid == session) hit = DPPaneID(panes + stride * k);
                }
                destroy(model, tabMeta);
                if (hit) return @{ @"tab": tid, @"pane": hit, @"window": [sw valueForKey:@"windowId"] ?: @"" };
            }
        }
    }
    *err = @"no Dia tab holds that Chromium tab";
    return nil;
}

// The user's window for a request: "window" (a Dia window id, from spacetabs), or the first user window.
static NSWindow *DPSpaceWindowFor(NSDictionary *req) {
    if (req[@"window"]) return [req[@"window"] isKindOfClass:NSString.class] ? DPWindowWithID(req[@"window"]) : nil;  // a named window that is gone is no window
    return DPLabMainWindow();
}
// The scripting window object for the same window.
static id DPScriptWindowFor(NSDictionary *req) {
    NSString *want = DPSpaceWindowFor(req).identifier;
    for (id sw in [NSApp valueForKey:@"appleScriptWindows"]) if ([[sw valueForKey:@"windowId"] isEqual:want]) return sw;
    return nil;
}
// The WindowBrowserContextControllers of a window, as a dictionary storage that DPLabStep indexes with "{i".
static id DPCtlsOf(NSWindow *w) {
    return w ? DPLabStep(DPLabStep(DPLabStep(w.windowController, @"viewModel"), @"delegate"), @"!windowBrowserContextControllers") : nil;
}
// The controller for a request: with "forTab", the one whose tab store knows that Dia tab id; else index "ctl".
static id DPSpaceCtl(NSDictionary *req) {
    id ctls = DPCtlsOf(DPSpaceWindowFor(req));
    if (![req[@"forTab"] isKindOfClass:NSString.class]) return DPLabStep(ctls, [NSString stringWithFormat:@"{%@", req[@"ctl"] ?: @0]);
    const void *tabMeta = DPSwiftMetadata("9TabModels0A5ModelV");
    if (!tabMeta || DPSwiftSize(tabMeta) > 1024 || !DPFeature(@"findtab", NULL)) return nil;
    for (int i = 0; i < 8; i++) {
        id c = DPLabStep(ctls, [NSString stringWithFormat:@"{%d", i]);
        Ivar qv = c ? class_getInstanceVariable(object_getClass(c), "tabQueryUtilities") : NULL;
        if (!qv) continue;
        uint8_t *q = (uint8_t *)(__bridge void *)c + ivar_getOffset(qv), model[1024] = { 0 };
        if (!DPQueryTab(q, req[@"forTab"], model)) continue;
        DPDestroyTab(model);
        return c;
    }
    return nil;
}
// Test-lab: the window's WindowTabUtilities (928 bytes, malloc'ed: free it), through the DynamicDependency
// accessor of the WindowBrowserContextController at index, with its DynamicDependencyProvider.
static uint8_t *DPLabWindowTabUtils(id ctl, NSString **err) {
        Ivar pv = ctl ? class_getInstanceVariable(object_getClass(ctl), "dynamicDependencyProvider") : NULL;
        Ivar wv = ctl ? class_getInstanceVariable(object_getClass(ctl), "_windowTabUtilities") : NULL;
        if (!pv || !wv) { *err = @"no controller"; return NULL; }
        void *prov = (void *)DPLabWord((uint8_t *)(__bridge void *)ctl + ivar_getOffset(pv));
        // The accessor takes any DynamicDependencyProviding (class-bound: object, witness table).
        const void *ctlMeta = DPSwiftMetadata("20WindowBrowserContext06WindowbC10ControllerC");
        const void *accMeta = DPFieldTypeMeta(DPFieldTypeMeta(ctlMeta, @"_windowTabUtilities"), @"accessor");
        if (!prov || !accMeta || *(uintptr_t *)accMeta != 0x302) { *err = @"no accessor type"; return NULL; }
        const uint8_t *ex = ((const uint8_t **)accMeta)[3];
        uint32_t exFlags = *(const uint32_t *)(ex + 8);
        uintptr_t pref = *(const uintptr_t *)(ex + 16 + ((exFlags & 0x40000000) ? 8 : 0));
        const void *(*conforms)(const void *, const void *) = dlsym(RTLD_DEFAULT, "swift_conformsToProtocol");
        const void *pwt = (pref & 1) ? NULL : conforms((__bridge const void *)object_getClass((__bridge id)prov), (const void *)pref);
        if (!pwt) { *err = @"no DynamicDependencyProviding conformance"; return NULL; }
        uint8_t *wtu = (uint8_t *)(__bridge void *)ctl + ivar_getOffset(wv);
        typedef void (*AccFn)(__attribute__((swift_indirect_result)) void *, void *, const void *, __attribute__((swift_context)) void *) __attribute__((swiftcall));
        const void *wm = DPOwnerMeta(@"W");
        if (!wm || DPSwiftSize(wm) > 2048) { *err = @"WindowTabUtilities: type not found or too big"; return NULL; }
        uint8_t *utils = calloc(1, 2048);
        ((AccFn)DPLabWord(wtu))(utils, prov, pwt, (void *)DPLabWord(wtu + 8));
    // Optional<WindowTabUtilities>.none leaves no pointer in it: every closure field holds a code address.
    BOOL some = NO;
    for (size_t i = 0; i + 8 <= DPSwiftSize(wm) && !some; i += 8) some = DPLabWord(utils + i) >= 4096;
    if (!some) { free(utils); *err = @"no WindowTabUtilities"; return NULL; }
    return utils;
}
// Test-lab: a pointer to the live value of a dependency, such as "ADKClient.ADKClient", read from the
// shared Dependencies.CachedValues cache (Dia strips the Dependencies symbols, so no getter can be called).
// The cache keeps the value alive. Use the pointer at once, on the main queue.
static void *DPLabCachedDependency(NSString *typeName) {
    id cache = DPLabStep(DPLabStep(DPLabAppController(), @"integrator"), @"+16");
    if (![NSStringFromClass([cache class]) isEqualToString:@"Dependencies.CachedValues"]) return NULL;
    uint8_t *st = (uint8_t *)DPLabWord((uint8_t *)(__bridge void *)cache + 24);
    const void *cv = DPSwiftMetadata("12Dependencies12CachedValuesC11CachedValueV");
    if (!st || !cv) return NULL;
    size_t stride = *(size_t *)((uint8_t *)((void **)cv)[-1] + 0x48);
    int8_t scale = 0; DPLabRead(st + 32, &scale, 1);
    uint8_t *values = (uint8_t *)DPLabWord(st + 56);
    if (scale < 0 || scale > 20 || !values) return NULL;
    for (long b = 0; b < (1L << scale); b++) {
        if (!(DPLabWord(st + 64 + 8 * (b / 64)) & (1ULL << (b % 64)))) continue;
        uint8_t *v = values + stride * b;                  // CachedValue.base: any Sendable (3-word buffer, then metadata)
        const void *meta = (const void *)DPLabWord(v + 24);
        if (!meta || ![DPTypeName(meta) isEqualToString:typeName]) continue;
        return DPSwiftSize(meta) > 24 ? (void *)(DPLabWord(v) + 16) : (void *)v;
    }
    return NULL;
}

// Test-lab: reads a native Swift String held in two words, without calling Swift. nil if it is not one.
static NSString *DPLabSwiftStr(uint64_t w0, uint64_t w1) {
    uint8_t top = w1 >> 56;
    if ((top & 0xF0) == 0xE0) {  // small ASCII/UTF-8 string, up to 15 bytes inline
        uint8_t b[16]; memcpy(b, &w0, 8); memcpy(b + 8, &w1, 8);
        size_t n = top & 0x0F;
        return n <= 15 ? [[NSString alloc] initWithBytes:b length:n encoding:NSUTF8StringEncoding] : nil;
    }
    uint8_t disc = top >> 4;
    if (disc & 0x4) {  // bridged: an Objective-C string object
        id o = DPLabHeapObject((void *)(w1 & 0x0FFFFFFFFFFFFFFFULL));
        return [o isKindOfClass:NSString.class] ? o : nil;
    }
    if (!(disc & 0x2)) {  // native large string: count in w0 low 48 bits, UTF-8 at object + 32
        size_t n = w0 & 0xFFFFFFFFFFFFULL; uintptr_t p = (w1 & 0x0FFFFFFFFFFFFFFFULL) + 32;
        if (!n || n > 4096 || (w1 & 0x0FFFFFFFFFFFFFFFULL) < 0x100000000ULL) return nil;
        char *buf = malloc(n); BOOL ok = DPLabRead((void *)p, buf, n);
        NSString *s = ok ? [[NSString alloc] initWithBytes:buf length:n encoding:NSUTF8StringEncoding] : nil;
        free(buf); return s;
    }
    return nil;
}
// Test-lab: describes n words at p, with any Swift String found in a word pair.
static NSArray *DPLabWordsDesc(const uint8_t *p, size_t n) {
    NSMutableArray *out = [NSMutableArray array];
    for (size_t i = 0; i < n; i++) {
        uint64_t w = DPLabWord(p + 8 * i), w1 = i + 1 < n ? DPLabWord(p + 8 * i + 8) : 0;
        NSString *s = i + 1 < n ? DPLabSwiftStr(w, w1) : nil;
        id o = DPLabHeapObject((void *)w);
        [out addObject:[NSString stringWithFormat:@"+%zu 0x%llx%@%@", 8 * i, w, o ? [@" " stringByAppendingString:NSStringFromClass(object_getClass(o))] : @"", s ? [NSString stringWithFormat:@" str(+%zu..)=\"%@\"", 8 * i, s] : @""]];
    }
    return out;
}
// Test-lab: the function and context of a closure field of the live ADKClient, by field name.
static BOOL DPLabADKField(NSString *name, void **fn, void **ctx) {
    uint8_t *v = DPLabCachedDependency(@"ADKClient.ADKClient");
    NSArray *f = DPSwiftStructFields(DPSwiftMetadata("9ADKClientAAV"))[name];
    if (!v || !f) return NO;
    size_t off = [f[0] unsignedLongValue];
    *fn = (void *)DPLabWord(v + off); *ctx = (void *)DPLabWord(v + off + 8);
    return *fn != NULL;
}
typedef void *(*DPFnStr)(uint64_t, uint64_t, __attribute__((swift_context)) void *) __attribute__((swiftcall));
// Test-lab: subscribes to an AnyPublisher<ADKClient.WebContentCreationResult, Never> with Combine's sink,
// and records each result. Combine is a system framework, so its symbols resolve. The cancellables are kept.
static NSMutableArray *DPEnsureLog;
static void *DPKeptCancellables[64]; static int DPKeptCount;
__attribute__((swiftcall)) static void DPEnsureDone(void *out, __attribute__((swift_context)) void *ctx) {
    if (!DPEnsureLog) DPEnsureLog = [NSMutableArray array];
    uint8_t *o = out;
    NSString *frame = DPLabSwiftStr(DPLabWord(o), DPLabWord(o + 8)) ?: @"?";
    uint8_t tag = 0; DPLabRead(o + 32, &tag, 1);
    [DPEnsureLog addObject:@{ @"frame": frame, @"wasRestored": @(o[16] != 0), @"tabSessionID": tag ? NSNull.null : @(DPLabWord(o + 24)), @"at": @([NSDate.date timeIntervalSince1970]) }];
}
static NSString *DPSinkCreationResult(void *pub, const void *pubMeta) {
    const void *(*conforms)(const void *, const void *) = dlsym(RTLD_DEFAULT, "swift_conformsToProtocol");
    const void *proto = dlsym(RTLD_DEFAULT, "$s7Combine9PublisherMp");
    typedef void *(*SinkFn)(void *, void *, const void *, const void *, __attribute__((swift_context)) void *) __attribute__((swiftcall));
    SinkFn sink = (SinkFn)dlsym(RTLD_DEFAULT, "$s7Combine9PublisherPAAs5NeverO7FailureRtzrlE4sink12receiveValueAA14AnyCancellableCy6OutputQzc_tF");
    const void *wt = conforms && proto ? conforms(pubMeta, proto) : NULL;
    if (!wt || !sink) return @"no sink or conformance";
    void *selfValue = pub;  // AnyPublisher is one box reference
    void *c = sink((void *)DPEnsureDone, NULL, pubMeta, wt, &selfValue);
    if (DPKeptCount < 64) DPKeptCancellables[DPKeptCount++] = c;
    return [NSString stringWithFormat:@"subscribed %p", c];
}
typedef void *(*DPFnVoid)(__attribute__((swift_context)) void *) __attribute__((swiftcall));

__attribute__((visibility("default"))) void DPCoreHandle(NSDictionary *req, DPReplyBlock reply) {
    DPCoreHandleInner(req, ^(id result, NSString *error) { reply(result ? DPJSONSafe(result) : nil, error); });
}

static void DPCoreHandleInner(NSDictionary *req, DPReplyBlock reply) {
    DPWantDepth = [req[@"depth"] isKindOfClass:NSNumber.class] ? [req[@"depth"] integerValue] : -1;
    NSString *cmd = req[@"cmd"], *tab = [req[@"tab"] isKindOfClass:NSString.class] ? req[@"tab"] : nil;
    // Draws a Dia window into a PNG in-process: what the window shows, with nothing raised or moved.
    // Optional rect {x,y,w,h} in window points, from the top left.
    // The real pixels of one of Dia's own windows, as the window server shows them: web content and
    // Core Animation layers included. An app may capture its own windows without screen-recording permission.
    // {"windowNumber", "path"}. CGWindowListCreateImage is gone from the macOS 15 SDK, so it comes from dlsym.
    if ([cmd isEqualToString:@"winshot"]) {
        typedef CGImageRef (*ShotFn)(CGRect, uint32_t, uint32_t, uint32_t);
        ShotFn shot = (ShotFn)dlsym(RTLD_DEFAULT, "CGWindowListCreateImage");
        NSWindow *w = [NSApp windowWithWindowNumber:[req[@"windowNumber"] integerValue]];
        if (!shot || !w || !req[@"path"]) return reply(nil, @"no capture function, window or path");
        CGImageRef im = shot(CGRectNull, 1 << 3 /* IncludingWindow */, (uint32_t)w.windowNumber, 1 | 8 /* IgnoreFraming, BestResolution */);
        if (!im) return reply(nil, @"the window server gave no image");
        NSData *png = [[[NSBitmapImageRep alloc] initWithCGImage:im] representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        size_t iw = CGImageGetWidth(im), ih = CGImageGetHeight(im);
        CGImageRelease(im);
        return reply(@{ @"written": @([png writeToFile:req[@"path"] atomically:YES]), @"w": @(iw), @"h": @(ih) }, nil);
    }
    if ([cmd isEqualToString:@"render"]) {
        NSWindow *win = nil;
        // {"agent": true}: the hidden agent window. It draws its toolbar like a user window, so this
        // shows real Dia chrome for a page without changing what the user's window shows.
        if ([req[@"agent"] boolValue]) win = DPAgentWindow();
        else for (NSWindow *w in NSApp.orderedWindows)
            if (w.isVisible && w.alphaValue > 0.5 && w.frame.size.width > 600 && [w.contentView isKindOfClass:NSView.class]) { win = w; break; }
        if (!win) return reply(nil, @"no visible Dia window");
        NSView *v = win.contentView.superview ?: win.contentView;
        NSRect r = v.bounds;
        NSDictionary *q = [req[@"rect"] isKindOfClass:NSDictionary.class] ? req[@"rect"] : nil;
        if (q) r = NSMakeRect([q[@"x"] doubleValue], v.isFlipped ? [q[@"y"] doubleValue] : NSHeight(v.bounds) - [q[@"y"] doubleValue] - [q[@"h"] doubleValue], [q[@"w"] doubleValue], [q[@"h"] doubleValue]);
        NSBitmapImageRep *rep = [v bitmapImageRepForCachingDisplayInRect:r];
        if (!rep) return reply(nil, @"could not make a bitmap");
        [v cacheDisplayInRect:r toBitmapImageRep:rep];
        NSString *path = [req[@"path"] isKindOfClass:NSString.class] ? req[@"path"] : [NSTemporaryDirectory() stringByAppendingPathComponent:@"dia-render.png"];
        BOOL ok = [[rep representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:path atomically:YES];
        return reply(ok ? @{ @"path": path, @"w": @(rep.pixelsWide), @"h": @(rep.pixelsHigh), @"window": @(win.windowNumber) } : nil, ok ? nil : @"could not write the PNG");
    }
    if ([cmd isEqualToString:@"rows"]) {
        NSMutableArray *out = [NSMutableArray array];
        for (NSView *row in DPAllTabRows()) {
            NSString *title = DPRowTitle(row);
            if (title) [out addObject:@{ @"title": title, @"depth": @(DPGroupDepth(row)), @"hidden": @(row.isHiddenOrHasHiddenAncestor) }];
        }
        return reply(out, nil);
    }
    // Diagnostic: how many views of each class the Dia windows hold. No titles, no page content.
    // Diagnostic: runtime class names that contain a text.
    if ([cmd isEqualToString:@"objclasses"]) {
        unsigned n = 0;
        Class *list = objc_copyClassList(&n);
        NSMutableArray *out = [NSMutableArray array];
        NSString *m = req[@"match"] ?: @"";
        for (unsigned i = 0; i < n; i++) { NSString *name = @(class_getName(list[i])); if ([name containsString:m]) [out addObject:name]; }
        free(list);
        [out sortUsingSelector:@selector(compare:)];
        return reply(out, nil);
    }
    if ([cmd isEqualToString:@"classes"]) {
        NSMutableDictionary<NSString *, NSNumber *> *counts = [NSMutableDictionary dictionary];
        __block void (^walk)(NSView *) = nil;
        __weak __block void (^weakWalk)(NSView *) = nil;
        weakWalk = walk = ^(NSView *v) {
            NSString *name = NSStringFromClass(v.class);
            counts[name] = @(counts[name].integerValue + 1);
            for (NSView *sub in v.subviews) weakWalk(sub);
        };
        for (NSWindow *window in NSApp.windows)
            if (DPIsKind(window, DPDiaWindow) && window.contentView) walk(window.contentView);
        return reply(counts, nil);
    }
    // Diagnostic: the sidebar's collection view items in order, with kind and frame. No titles.
    if ([cmd isEqualToString:@"cells"]) {
        NSMutableArray *out = [NSMutableArray array];
        for (NSWindow *window in NSApp.windows) {
            if (!window.isVisible || !DPIsKind(window, DPDiaWindow)) continue;
            NSView *cv = DPFindView(window.contentView, ^BOOL(NSView *v) { return [v isKindOfClass:NSCollectionView.class] && [NSStringFromClass(v.class) containsString:@"Tab"]; });
            if (!cv) cv = DPFindView(window.contentView, ^BOOL(NSView *v) { return [v isKindOfClass:NSCollectionView.class]; });
            NSCollectionView *c = (NSCollectionView *)cv;
            if (!c) continue;
            NSMutableArray *items = [NSMutableArray array];
            NSInteger total = 0;
            for (NSInteger sec = 0; sec < c.numberOfSections; sec++) total += [c numberOfItemsInSection:sec];
            NSArray *paths = [c.indexPathsForVisibleItems.allObjects sortedArrayUsingSelector:@selector(compare:)];
            for (NSIndexPath *ip in paths) {
                NSCollectionViewItem *item = [c itemAtIndexPath:ip];
                NSView *tabv = DPFindView(item.view, ^BOOL(NSView *v) { return DPIsKind(v, DPDiaTabView) || DPIsKind(v, DPDiaTabGroupCell); });
                NSString *kind = !tabv ? NSStringFromClass(item.view.subviews.firstObject.class ?: item.view.class) : DPIsKind(tabv, DPDiaTabView) ? @"tab" : @"group";
                NSRect f = tabv ? [tabv convertRect:tabv.bounds toView:c] : item.view.frame;
                [items addObject:[NSString stringWithFormat:@"%ld.%ld %@ x=%.0f y=%.0f w=%.0f h=%.0f", (long)ip.section, (long)ip.item, kind, f.origin.x, f.origin.y, f.size.width, f.size.height]];
            }
            [out addObject:@{ @"class": NSStringFromClass(c.class), @"sections": @(c.numberOfSections), @"total": @(total), @"visible": items }];
        }
        return reply(out, nil);
    }
    // Diagnostic: the class chain above one tab row, with frames. No titles.
    // Diagnostic: the view tree of the header of the group that holds `tab`. Classes and frames only.
    // {tab: Dia tab id, text (empty clears), status: italic}
    if ([cmd isEqualToString:@"rowline"]) {
        if (!tab || (!DPTabRowByID(tab, NULL) && !DPScriptTabByID(tab))) return reply(nil, @"no row with that Dia tab id");  // a row not shown now gets the line when it shows
        DPSetRowLine(tab, [req[@"text"] isKindOfClass:NSString.class] ? req[@"text"] : nil, [req[@"status"] boolValue]);
        return reply(@{ @"lines": @(DPRowLines.count) }, nil);
    }
    if ([cmd isEqualToString:@"agentlogos"]) { DPInstallAgentLogos(); return reply(@{ @"groups": @(DPApplyAgentLogos()) }, nil); }
    if ([cmd isEqualToString:@"headertree"]) {
        NSView *row = tab ? DPTabRow(tab) : nil;
        NSView *group = row ? DPGroupViewOf(row) : nil;
        NSView *header = group ? (DPFindHeader(group) ?: group) : nil;
        if (!header) return reply(nil, @"no group for that tab");
        NSMutableArray *out = [NSMutableArray array];
        __block void (^walk)(NSView *, NSInteger);
        __block __weak void (^weakWalk)(NSView *, NSInteger);
        weakWalk = walk = ^(NSView *v, NSInteger d) {
            if (d > 7 || out.count > 80) return;
            [out addObject:[NSString stringWithFormat:@"%@%@ %@%@", [@"" stringByPaddingToLength:d * 2 withString:@" " startingAtIndex:0], NSStringFromClass(v.class), NSStringFromRect(v.frame), v.isHidden ? @" hidden" : @""]];
            for (NSView *k in v.subviews) weakWalk(k, d + 1);
        };
        walk(header, 0);
        return reply(out, nil);
    }
    if ([cmd isEqualToString:@"ancestry"]) {
        NSView *row = tab ? DPTabRow(tab) : DPAllTabRows().firstObject;
        if (!row) return reply(nil, @"no row");
        NSMutableArray *out = [NSMutableArray array];
        for (NSView *v = row; v && out.count < 25; v = v.superview)
            [out addObject:[NSString stringWithFormat:@"%@ %@", NSStringFromClass(v.class), NSStringFromRect(v.frame)]];
        return reply(out, nil);
    }
    // Diagnostic: methods and ivars of a class (and its superclasses up to NSView) whose name has `match`.
    if ([cmd isEqualToString:@"introspect"]) {
        NSString *cls = req[@"class"], *match = [req[@"match"] lowercaseString] ?: @"";
        NSMutableArray *out = [NSMutableArray array];
        for (Class c = objc_getClass(cls.UTF8String); c && c != NSView.class && c != NSObject.class; c = class_getSuperclass(c)) {
            unsigned n = 0;
            Method *ms = class_copyMethodList(c, &n);
            for (unsigned i = 0; i < n; i++) { NSString *m = NSStringFromSelector(method_getName(ms[i])); if (!match.length || [m.lowercaseString containsString:match]) [out addObject:[NSString stringWithFormat:@"%s -%@", class_getName(c), m]]; }
            free(ms);
            Ivar *vs = class_copyIvarList(c, &n);
            for (unsigned i = 0; i < n; i++) { NSString *v = @(ivar_getName(vs[i]) ?: ""); if (!match.length || [v.lowercaseString containsString:match]) [out addObject:[NSString stringWithFormat:@"%s ivar %@ %s", class_getName(c), v, ivar_getTypeEncoding(vs[i]) ?: ""]]; }
            free(vs);
        }
        return reply(out, nil);
    }
    // Diagnostic: Accessibility custom actions of the first group cell on screen and of one tab row.
    if ([cmd isEqualToString:@"axactions"]) {
        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        NSView *cell = nil;
        for (NSView *g in DPFindViews(DPDiaTabGroupCell)) if (g.window.isVisible && !g.isHiddenOrHasHiddenAncestor) { cell = g; break; }
        NSView *row = DPAllTabRows().firstObject;
        for (NSView *v in @[ cell ?: NSNull.null, row ?: NSNull.null ]) {
            if ((id)v == NSNull.null) continue;
            NSMutableArray *names = [NSMutableArray array];
            for (NSAccessibilityCustomAction *a in v.accessibilityCustomActions) [names addObject:a.name ?: @"?"];
            NSMutableArray *std = [NSMutableArray array];
            (void)std;
            out[NSStringFromClass(v.class)] = @{ @"custom": names, @"actions": std, @"role": v.accessibilityRole ?: @"" };
        }
        return reply(out, nil);
    }
    if ([cmd isEqualToString:@"popoverlog"]) {
        NSArray *out = [DPPopoverLog copy];
        if ([req[@"clear"] boolValue]) [DPPopoverLog removeAllObjects];
        return reply(out ?: @[], nil);
    }
    // Diagnostic: from each tab row down to its content controllers; class names and session ids only.
    if ([cmd isEqualToString:@"tabsessions"]) {
        NSMutableArray *out = [NSMutableArray array];
        for (NSView *tab in DPAllTabRows()) {
            NSMutableDictionary *r = [NSMutableDictionary dictionary];
            NSMutableArray *contentViews = [NSMutableArray array];
            id views = DPSwiftValue(tab, @"contentViews");
            if ([views isKindOfClass:NSDictionary.class]) [contentViews addObjectsFromArray:[views allValues]];
            id coalesced = DPSwiftValue(tab, @"coalescedContentView");
            if (coalesced) [contentViews addObject:coalesced];
            NSMutableArray *found = [NSMutableArray array];
            for (id cv in contentViews) {
                id vm = DPSwiftValue(cv, @"viewModel");
                id ctrl = DPSwiftValue(vm, @"delegate");
                r[@"ctrl"] = ctrl ? NSStringFromClass([ctrl class]) : @"nil";
                id panes = DPSwiftValue(ctrl, @"paneControllers");
                NSArray *entries = [panes isKindOfClass:NSDictionary.class] ? [panes allValues] : [panes isKindOfClass:NSArray.class] ? panes : (ctrl ? @[ ctrl ] : @[]);
                for (id e in entries) {
                    id c = DPSwiftValue(e, @"controller") ?: e;
                    NSMutableDictionary *f = [NSMutableDictionary dictionaryWithObject:NSStringFromClass([c class]) forKey:@"pane"];
                    for (NSString *k in @[ @"tabSessionID", @"webContentController", @"webContent", @"contentController", @"browserContent" ]) {
                        id v = DPSwiftValue(c, k);
                        if (v) f[k] = [v isKindOfClass:NSNumber.class] ? v : NSStringFromClass([v class]);
                        id inner = [v isKindOfClass:NSNumber.class] ? nil : DPSwiftValue(v, @"tabSessionID");
                        if (inner) f[[k stringByAppendingString:@".tabSessionID"]] = [inner description];
                    }
                    [found addObject:f];
                }
            }
            r[@"panes"] = found;
            [out addObject:r];
            if (out.count >= 4) break;
        }
        return reply(out, nil);
    }
    // Diagnostic: Dia's scripting model, read in-process. Counts, id shapes and delegate classes only.
    if ([cmd isEqualToString:@"scriptprobe"]) {
        NSArray *wins = [NSApp valueForKey:@"appleScriptWindows"];
        NSMutableArray *out = [NSMutableArray array];
        for (id w in wins) {
            id del = DPSwiftValue(w, @"delegate");
            [out addObject:[NSString stringWithFormat:@"window %@ delegate=%@", [w valueForKey:@"windowId"], del ? NSStringFromClass([del class]) : @"nil"]];
            for (id p in [w valueForKey:@"appleScriptProfiles"]) {
                NSArray *tabs = [p valueForKey:@"appleScriptTabs"];
                id pdel = DPSwiftValue(p, @"delegate"), t0 = tabs.firstObject;
                [out addObject:[NSString stringWithFormat:@"  profile %@ tabs=%lu spaceID=%@ delegate=%@ tabDelegate=%@ loadedNow=%lu",
                    [p valueForKey:@"name"], (unsigned long)tabs.count, [DPSwiftValue(p, @"spaceID") description] ?: @"?", pdel ? NSStringFromClass([pdel class]) : @"nil",
                    t0 && DPSwiftValue(t0, @"delegate") ? NSStringFromClass([DPSwiftValue(t0, @"delegate") class]) : @"nil",
                    (unsigned long)[[tabs filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"loading == YES"]] count]]];
            }
        }
        return reply(out, nil);
    }
    // Diagnostic: every sidebar collection view in Dia's windows, with its item count and position.
    if ([cmd isEqualToString:@"lists"]) {
        NSMutableArray *out = [NSMutableArray array];
        for (NSWindow *w in NSApp.windows) {
            if (!DPIsKind(w, DPDiaWindow)) continue;
            NSMutableArray *cvs = [NSMutableArray array];
            __block void (^walk)(NSView *);
            __weak __block void (^weak)(NSView *);
            weak = walk = ^(NSView *v) { if ([v isKindOfClass:NSCollectionView.class] && [NSStringFromClass(v.class) containsString:@"TabList"]) [cvs addObject:v]; for (NSView *sub in v.subviews) weak(sub); };
            walk(w.contentView);
            for (NSCollectionView *c in cvs) {
                NSInteger total = 0;
                for (NSInteger sec = 0; sec < c.numberOfSections; sec++) total += [c numberOfItemsInSection:sec];
                NSRect inWin = [c convertRect:c.visibleRect toView:nil];
                [out addObject:[NSString stringWithFormat:@"window %ld visible=%d list total=%ld onScreenItems=%lu visibleRectInWindow=%@ hidden=%d",
                    (long)w.windowNumber, w.isVisible, (long)total, (unsigned long)c.indexPathsForVisibleItems.count, NSStringFromRect(inWin), c.isHiddenOrHasHiddenAncestor]];
            }
        }
        return reply(out, nil);
    }
    // Diagnostic: the class of each named field along a key path from the first tab row's content controller.
    if ([cmd isEqualToString:@"probe"]) {
        NSView *tab = DPAllTabRows().firstObject;
        id cv = DPSwiftValue(tab, @"coalescedContentView");
        if (!cv) { id views = DPSwiftValue(tab, @"contentViews"); cv = [views isKindOfClass:NSDictionary.class] ? [views allValues].firstObject : nil; }
        id ctrl = DPSwiftValue(DPSwiftValue(cv, @"viewModel"), @"delegate");
        id panes = DPSwiftValue(ctrl, @"paneControllers");
        id obj = [panes isKindOfClass:NSDictionary.class] ? [panes allValues].firstObject : ctrl;
        obj = DPSwiftValue(obj, @"controller") ?: obj;
        NSMutableArray *out = [NSMutableArray arrayWithObject:NSStringFromClass([obj class])];
        for (NSString *k in req[@"path"] ?: @[]) {
            obj = DPSwiftValue(obj, k);
            [out addObject:[NSString stringWithFormat:@"%@ -> %@", k, obj ? NSStringFromClass([obj class]) : @"nil"]];
            if (!obj) break;
        }
        return reply(out, nil);
    }
    if ([cmd isEqualToString:@"agentwindow"]) {
        return DPEnsureAgentWindow(^(NSWindow *w, NSString *err) {
            if (!w) return reply(nil, err);
            reply(@{ @"window": @(w.windowNumber), @"alpha": @(w.alphaValue), @"key": @(w.isKeyWindow), @"windows": @(NSApp.windows.count) }, nil);
        });
    }
    if ([cmd isEqualToString:@"windowids"]) {
        NSMutableArray *out = [NSMutableArray array];
        for (NSWindow *w in NSApp.windows) if (DPIsKind(w, DPDiaWindow))
            [out addObject:[NSString stringWithFormat:@"%ld identifier=%@ agent=%d visible=%d", (long)w.windowNumber, w.identifier ?: @"", DPIsAgentWindow(w), w.isVisible]];
        for (id sw in [NSApp valueForKey:@"appleScriptWindows"]) [out addObject:[NSString stringWithFormat:@"script %@", [sw valueForKey:@"windowId"]]];
        return reply(out, nil);
    }
    // Selects a tab, by Dia id, in the agent window only. The tab loads there; the user's window
    // keeps its space and its selected tab. Dia's scripted focus runs with all window raising blocked.
    if ([cmd isEqualToString:@"agentfocus"]) {
        NSString *tid = req[@"id"];
        return DPEnsureAgentWindow(^(NSWindow *w, NSString *err) {
            if (!w) return reply(nil, err);
            id sw = nil;
            for (id x in [NSApp valueForKey:@"appleScriptWindows"]) if ([[x valueForKey:@"windowId"] isEqual:w.identifier]) sw = x;
            if (!sw) return reply(nil, @"no scripting window for the agent window");
            id target = nil; NSString *space = nil;
            for (id p in [sw valueForKey:@"appleScriptProfiles"])
                for (id t in [p valueForKey:@"appleScriptTabs"]) if ([[t valueForKey:@"tabId"] isEqual:tid]) { target = t; space = [p valueForKey:@"name"]; }
            if (!target) {
                NSMutableArray *seen = [NSMutableArray array];
                for (id p in [sw valueForKey:@"appleScriptProfiles"]) {
                    NSArray *ts = [p valueForKey:@"appleScriptTabs"];
                    id first = ts.firstObject;
                    [seen addObject:[NSString stringWithFormat:@"%@:%lu firstIdClass=%@", [p valueForKey:@"name"], (unsigned long)ts.count, first ? NSStringFromClass([[first valueForKey:@"tabId"] class]) : @"-"]];
                }
                return reply(nil, [NSString stringWithFormat:@"no tab with id %@ in agent window (%@)", tid, [seen componentsJoinedByString:@", "]]);
            }
            NSWindow *userKey = NSApp.keyWindow;
            NSResponder *userResponder = userKey.firstResponder;
            DPAgentAction = YES;
            @try { ((void (*)(id, SEL, id))objc_msgSend)(target, @selector(focus:), nil); }
            @catch (NSException *e) { DPAgentAction = NO; return reply(nil, e.reason ?: e.name); }
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                DPAgentAction = NO;
                if (userKey && userKey.firstResponder != userResponder && userResponder) [userKey makeFirstResponder:userResponder];
                id now = nil;
                for (id x in [NSApp valueForKey:@"appleScriptWindows"]) if ([[x valueForKey:@"windowId"] isEqual:w.identifier]) now = x;
                reply(@{ @"space": space ?: @"", @"agentSpace": [[now valueForKey:@"activeProfile"] valueForKey:@"name"] ?: @"",
                         @"agentActiveTab": [[now valueForKey:@"activeTab"] valueForKey:@"tabId"] ?: @"" }, nil);
            });
        });
    }
    // No "wake by selecting the tab in the user's window": measured, it shows the other space for
    // about 300 ms and brings Dia to the front, even with screen updates disabled.
    // Loads a sleeping tab of the user's window in place, in any space, and puts the user's view back.
    // Dia loads a tab only when a window shows it. So the core covers the user's window with a still
    // picture of it (taken by the daemon, which may record the screen), shows the tab, shows the
    // user's space and tab again, and removes the picture. Hooks stop any raise or activation.
    // Diagnostic: the content chain behind one on-screen row, by Dia tab id.
    if ([cmd isEqualToString:@"tabchain"]) {
        NSString *err = nil;
        NSView *row = DPTabRowByID(req[@"tab"], &err);
        if (!row) return reply(nil, err);
        NSMutableArray *out = [NSMutableArray array];
        NSMutableArray *cvs = [NSMutableArray array];
        id views = DPSwiftValue(row, @"contentViews");
        if ([views isKindOfClass:NSDictionary.class]) [cvs addObjectsFromArray:[views allValues]];
        id co = DPSwiftValue(row, @"coalescedContentView"); if (co) [cvs addObject:co];
        for (id cv in cvs) {
            id ctrl = DPSwiftValue(DPSwiftValue(cv, @"viewModel"), @"delegate");
            [out addObject:[NSString stringWithFormat:@"ctrl %@", ctrl ? NSStringFromClass([ctrl class]) : @"nil"]];
            id panes = DPSwiftValue(ctrl, @"paneControllers");
            NSArray *entries = [panes isKindOfClass:NSDictionary.class] ? [panes allValues] : ctrl ? @[ ctrl ] : @[];
            for (id e in entries) {
                id c = DPSwiftValue(e, @"controller") ?: e;
                [out addObject:[NSString stringWithFormat:@" pane %@ liveItem=%@", NSStringFromClass([c class]), DPSwiftValue(c, @"liveItemController") ? NSStringFromClass([DPSwiftValue(c, @"liveItemController") class]) : @"nil"]];
                for (NSString *k in @[ @"liveItemController", @"webContentController", @"contentController", @"pageController" ]) {
                    id x = DPSwiftValue(c, k);
                    if (!x) continue;
                    [out addObject:[NSString stringWithFormat:@"  %@ = %@", k, NSStringFromClass([x class])]];
                    for (NSString *k2 in @[ @"webContentController", @"controller", @"webContent", @"tabSessionID", @"webContentID", @"contentController" ]) {
                        id y = DPSwiftValue(x, k2);
                        if (y) [out addObject:[NSString stringWithFormat:@"   %@.%@ = %@ %@", k, k2, NSStringFromClass([y class]), [[y description] substringToIndex:MIN((NSUInteger)120, [y description].length)]]];
                    }
                }
            }
        }
        return reply(out, nil);
    }
    // Diagnostic: walk Swift fields from a row's TabContentController and list the last object's fields.
    if ([cmd isEqualToString:@"swiftpath"]) {
        NSString *err = nil;
        NSView *row = DPTabRowByID(req[@"tab"], &err);
        if (!row) return reply(nil, err);
        id co = DPSwiftValue(row, @"coalescedContentView");
        id ctrl = DPSwiftValue(DPSwiftValue(co, @"viewModel"), @"delegate");
        id panes = DPSwiftValue(ctrl, @"paneControllers");
        id obj = nil;
        for (id e in ([panes isKindOfClass:NSDictionary.class] ? [panes allValues] : @[])) obj = DPSwiftValue(e, @"controller") ?: e;
        NSMutableArray *trail = [NSMutableArray array];
        for (NSString *k in req[@"path"] ?: @[]) {
            obj = DPSwiftValue(obj, k);
            [trail addObject:[NSString stringWithFormat:@"%@: %@", k, obj ? NSStringFromClass([obj class]) : @"nil"]];
            if (!obj) break;
        }
        NSString *fields = @"";
        if (obj && [obj respondsToSelector:sel_registerName("_safeSwiftDebugPrintAllFields")]) {
            id f = ((id (*)(id, SEL))objc_msgSend)(obj, sel_registerName("_safeSwiftDebugPrintAllFields"));
            fields = [f description] ?: @"";
        }
        unsigned n = 0; NSMutableArray *ivars = [NSMutableArray array];
        for (Class c = [obj class]; c && c != NSObject.class; c = class_getSuperclass(c)) {
            Ivar *iv = class_copyIvarList(c, &n);
            for (unsigned i = 0; i < n; i++) [ivars addObject:@(ivar_getName(iv[i]))];
            free(iv);
            if ([NSStringFromClass(c) hasPrefix:@"_Tt"]) break;
        }
        return reply(@{ @"trail": trail, @"class": obj ? NSStringFromClass([obj class]) : @"nil", @"ivars": ivars, @"fields": fields }, nil);
    }
    // Experiment: run Dia's own scripting "execute" on a tab of the user's window, in-process.
    if ([cmd isEqualToString:@"scriptexec"]) {
        id sw = nil, p = nil, t = nil;
        if (!DPFindScriptTab(req[@"tab"], &sw, &p, &t)) return reply(nil, @"no such tab");
        NSWindow *w = DPWindowWithID([sw valueForKey:@"windowId"]);
        id browser = w ? DPBrowserOfWindow(w) : nil;
        NSNumber *allowed = [browser respondsToSelector:sel_registerName("isJavaScriptFromAppleEventsAllowed")] ? @(((BOOL (*)(id, SEL))objc_msgSend)(browser, sel_registerName("isJavaScriptFromAppleEventsAllowed"))) : nil;
        NSScriptCommand *c = [[NSScriptCommand alloc] init];
        c.arguments = @{ @"javascript": req[@"js"] ?: @"document.title" };
        id result = nil; NSString *exc = nil;
        DPAgentAction = YES;
        @try { result = ((id (*)(id, SEL, id))objc_msgSend)(t, sel_registerName("executeJavascript:"), c); }
        @catch (NSException *e) { exc = e.reason ?: e.name; }
        DPAfter(1.0, ^{
            DPAgentAction = NO;
            reply(@{ @"allowedOnShownBrowser": allowed ?: NSNull.null, @"result": result ? [result description] : @"nil",
                     @"exception": exc ?: @"", @"errorNumber": @(c.scriptErrorNumber), @"errorString": c.scriptErrorString ?: @"" }, nil);
        });
        return;
    }
    // Experiment: which NSProcessInfo or NSUserDefaults reads happen during a scripting execute.
    if ([cmd isEqualToString:@"argtrace"]) {
        static IMP origArgs; static NSMutableArray *seen; static BOOL on;
        if (!origArgs) {
            Method m = class_getInstanceMethod(NSProcessInfo.class, @selector(arguments));
            origArgs = method_setImplementation(m, imp_implementationWithBlock(^NSArray *(NSProcessInfo *pi) {
                NSArray *a = ((NSArray *(*)(id, SEL))origArgs)(pi, @selector(arguments));
                if (on) [seen addObject:@"NSProcessInfo.arguments"];
                return a;
            }));
        }
        seen = [NSMutableArray array]; on = YES;
        id sw = nil, p = nil, t = nil;
        if (!DPFindScriptTab(req[@"tab"], &sw, &p, &t)) { on = NO; return reply(nil, @"no such tab"); }
        NSScriptCommand *c = [[NSScriptCommand alloc] init];
        c.arguments = @{ @"javascript": @"1" };
        @try { ((id (*)(id, SEL, id))objc_msgSend)(t, sel_registerName("executeJavascript:"), c); } @catch (NSException *e) {}
        on = NO;
        return reply(@{ @"reads": seen, @"error": c.scriptErrorString ?: @"" }, nil);
    }
    // Diagnostic: where a method's code sits in its image, for static disassembly.
    if ([cmd isEqualToString:@"impaddr"]) {
        Method m = class_getInstanceMethod(objc_getClass([req[@"class"] UTF8String]), sel_registerName([req[@"sel"] UTF8String]));
        if (!m) return reply(nil, @"no such method");
        Dl_info info; IMP imp = method_getImplementation(m);
        if (!dladdr((void *)imp, &info)) return reply(nil, @"dladdr failed");
        return reply(@{ @"image": @(info.dli_fname), @"offset": [NSString stringWithFormat:@"0x%lx", (uintptr_t)imp - (uintptr_t)info.dli_fbase] }, nil);
    }
    // Diagnostic: the tab-store delegate of the user's shown browser and its selectors.
    if ([cmd isEqualToString:@"delegateinfo"]) {
        NSWindow *w = nil;
        NSWindow *agent = DPAgentWindow();
        for (NSWindow *x in NSApp.windows) if (x != agent && x.isVisible && x.identifier.length == 36) w = x;
        id browser = DPBrowserOfWindow(w);
        id d = DPGroupingDelegate(browser);
        NSMutableArray *out = [NSMutableArray array];
        for (Class c = [d class]; c && c != NSObject.class; c = class_getSuperclass(c)) {
            unsigned n = 0; Method *ms = class_copyMethodList(c, &n);
            for (unsigned i = 0; i < n; i++) { NSString *m = NSStringFromSelector(method_getName(ms[i])); if ([m hasPrefix:@"browser"]) [out addObject:m]; }
            free(ms);
        }
        return reply(@{ @"delegateClass": d ? NSStringFromClass([d class]) : @"nil", @"tracked": @(DPTrackedContents(browser).count), @"selectors": out }, nil);
    }
    // Experiment: restore one session id in the user's shown browser.
    if ([cmd isEqualToString:@"restoreone"]) {
        NSWindow *agent = DPAgentWindow(), *w = nil;
        for (NSWindow *x in NSApp.windows) if (x != agent && x.isVisible && x.identifier.length == 36) w = x;
        id b = DPBrowserOfWindow(w);
        id sid = ((id (*)(id, SEL, int))objc_msgSend)([objc_getClass("ArcSessionID") alloc], sel_registerName("initWithID:"), [req[@"id"] intValue]);
        id r = nil; NSString *exc = nil;
        DPAgentAction = YES;
        @try { r = ((id (*)(id, SEL, id))objc_msgSend)(b, sel_registerName("restoreWebContentsWithSessionId:"), sid); } @catch (NSException *e) { exc = e.reason; }
        DPAfter(1.0, ^{ DPAgentAction = NO;
            reply(@{ @"result": r ? [NSString stringWithFormat:@"%@ session=%@ url=%@", NSStringFromClass([r class]), [[r valueForKey:@"sessionId"] valueForKey:@"identifier"], [r respondsToSelector:@selector(url)] ? [r valueForKey:@"url"] : @""] : @"nil", @"exception": exc ?: @"" }, nil); });
        return;
    }
    // Diagnostic: every window with its class and title, and the AX elements of one window.
    if ([cmd isEqualToString:@"axdump"]) {
        NSMutableArray *out = [NSMutableArray array];
        for (NSWindow *w in NSApp.windows) [out addObject:[NSString stringWithFormat:@"win %ld %@ '%@' visible=%d", (long)w.windowNumber, NSStringFromClass(w.class), w.title, w.isVisible]];
        NSWindow *target = nil;
        for (NSWindow *w in NSApp.windows) if (w.windowNumber == [req[@"window"] integerValue]) target = w;
        __block void (^walk)(id, int);
        __weak __block void (^weakWalk)(id, int);
        weakWalk = walk = ^(id el, int depth) {
            if (depth > 25 || out.count > 400) return;
            NSString *role = [el respondsToSelector:@selector(accessibilityRole)] ? [el accessibilityRole] : @"";
            NSString *label = [el respondsToSelector:@selector(accessibilityLabel)] ? [el accessibilityLabel] : @"";
            id value = [el respondsToSelector:@selector(accessibilityValue)] ? [el accessibilityValue] : nil;
            NSString *title = [el respondsToSelector:@selector(accessibilityTitle)] ? [el accessibilityTitle] : @"";
            if (role.length && ![role isEqualToString:@"AXGroup"]) [out addObject:[NSString stringWithFormat:@"%*s%@ title=%@ label=%@ value=%@", depth, "", role, title ?: @"", label ?: @"", [value description] ?: @""]];
            for (id c in ([el respondsToSelector:@selector(accessibilityChildren)] ? [el accessibilityChildren] : @[])) weakWalk(c, depth + 1);
        };
        if (target) walk(target, 0);
        return reply(out, nil);
    }
    // Test-lab helper: press a button or set a text field in one window, by AX role and title or label.
    if ([cmd isEqualToString:@"axact"]) {
        NSWindow *target = nil;
        for (NSWindow *w in NSApp.windows) if (w.windowNumber == [req[@"window"] integerValue]) target = w;
        __block id hit = nil;
        __block void (^walk)(id, int);
        __weak __block void (^weakWalk)(id, int);
        weakWalk = walk = ^(id el, int depth) {
            if (hit || depth > 25) return;
            NSString *role = [el respondsToSelector:@selector(accessibilityRole)] ? [el accessibilityRole] : @"";
            NSString *t = [el respondsToSelector:@selector(accessibilityTitle)] ? [el accessibilityTitle] : @"";
            NSString *l = [el respondsToSelector:@selector(accessibilityLabel)] ? [el accessibilityLabel] : @"";
            if ([role isEqualToString:req[@"role"]] && (!req[@"name"] || [t isEqualToString:req[@"name"]] || [l isEqualToString:req[@"name"]])) { hit = el; return; }
            for (id c in ([el respondsToSelector:@selector(accessibilityChildren)] ? [el accessibilityChildren] : @[])) weakWalk(c, depth + 1);
        };
        if (target) walk(target, 0);
        if (!hit) return reply(nil, @"no such element");
        BOOL ok = NO;
        if ([req[@"action"] isEqualToString:@"press"]) { ok = [hit accessibilityPerformPress]; if (!ok && [hit respondsToSelector:@selector(accessibilityPerformAction:)]) { [hit accessibilityPerformAction:NSAccessibilityPressAction]; ok = YES; } }
        else { [hit setAccessibilityValue:req[@"value"]]; ok = YES; }
        return reply(@{ @"ok": @(ok) }, nil);
    }
    // Test-lab helper: type into the first text field of a window through its field editor, or
    // click an NSButton by title. Only for the lab Dia, never the user's Dia.
    if ([cmd isEqualToString:@"labform"]) {
        NSWindow *target = nil;
        for (NSWindow *w in NSApp.windows) if (w.windowNumber == [req[@"window"] integerValue]) target = w;
        NSMutableArray *fields = [NSMutableArray array], *buttons = [NSMutableArray array];
        __block void (^walk)(NSView *);
        __weak __block void (^weakWalk)(NSView *);
        weakWalk = walk = ^(NSView *v) {
            if ([v isKindOfClass:NSTextField.class] && ((NSTextField *)v).isEditable) [fields addObject:v];
            if ([v isKindOfClass:NSButton.class]) [buttons addObject:v];
            for (NSView *sub in v.subviews) weakWalk(sub);
        };
        walk(target.contentView.superview ?: target.contentView);
        if (req[@"type"]) {
            NSTextField *f = fields.firstObject;
            if (!f) return reply(nil, @"no editable text field");
            [target makeFirstResponder:f];
            NSText *editor = [target fieldEditor:YES forObject:f];
            [editor insertText:req[@"type"]];
            return reply(@{ @"typed": f.stringValue ?: @"" }, nil);
        }
        NSMutableArray *names = [NSMutableArray array];
        for (NSButton *b in buttons) { [names addObject:b.title ?: @""]; if (req[@"click"] && [b.title isEqualToString:req[@"click"]]) { [b performClick:nil]; return reply(@{ @"clicked": b.title }, nil); } }
        return reply(@{ @"fields": @(fields.count), @"buttons": names }, nil);
    }
    // Test-lab diagnostic: follow Swift fields by name from a root object, and list the fields of the
    // last object. A step "#3" takes element 3 of an array, or of a dictionary's values. Lab only.
    if ([cmd isEqualToString:@"walk"]) {
        if (!DPIsLab()) return reply(nil, @"walk works only in the lab Dia");
        DPLabLoadClasses();
        id obj = DPLabRoot(req[@"root"], req[@"tab"]);
        NSMutableArray *trail = [NSMutableArray array];
        for (NSString *k in req[@"path"] ?: @[]) {
            obj = DPLabStep(obj, k);
            [trail addObject:[NSString stringWithFormat:@"%@: %@", k, obj ? NSStringFromClass([obj class]) : @"nil"]];
            if (!obj) break;
        }
        DPLabWordsFrom = (size_t)[req[@"from"] integerValue] & ~(size_t)7;
        return reply(@{ @"trail": trail, @"object": DPLabDescribe(obj, [req[@"desc"] boolValue]) }, nil);
    }
    // Test-lab diagnostic: the witness table of a weak existential delegate, on a scripting tab,
    // space ("space": name) or window object, with each entry as an offset in its image. Lab only.
    if ([cmd isEqualToString:@"witnesses"]) {
        if (!DPIsLab()) return reply(nil, @"witnesses works only in the lab Dia");
        id o = nil;
        for (id x in [NSApp valueForKey:@"appleScriptWindows"]) {
            if ([req[@"of"] isEqual:@"window"]) o = x;
            for (id q in [x valueForKey:@"appleScriptProfiles"]) { if ([[q valueForKey:@"name"] isEqual:req[@"space"]]) o = q; for (id y in [q valueForKey:@"appleScriptTabs"]) if ([[y valueForKey:@"tabId"] isEqual:req[@"tab"]]) o = y; }
        }
        Ivar dv = o ? class_getInstanceVariable([o class], "delegate") : NULL;
        if (!dv) return reply(nil, @"no object or no delegate");
        void **wt = (void **)DPLabWord((uint8_t *)(__bridge void *)o + ivar_getOffset(dv) + 8);
        NSMutableArray *ws = [NSMutableArray array];
        for (int i = 0; i < [req[@"n"] intValue] && i < 64 && wt; i++) {
            void *f = (void *)DPLabWord(wt + i); Dl_info info;
            [ws addObject:dladdr(f, &info) ? [NSString stringWithFormat:@"%d 0x%lx %s", i, (uintptr_t)f - (uintptr_t)info.dli_fbase + ((uintptr_t)info.dli_fbase == (uintptr_t)_dyld_get_image_header(0) ? 0x100000000UL : 0), strrchr(info.dli_fname, '/') + 1] : [NSString stringWithFormat:@"%d %p", i, f]];
        }
        return reply(@{ @"class": NSStringFromClass([o class]), @"witnesses": ws }, nil);
    }
    if ([cmd isEqualToString:@"dlsym"]) {  // test-lab diagnostic: which symbols resolve
        if (!DPIsLab()) return reply(nil, @"dlsym works only in the lab Dia");
        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        for (NSString *n in req[@"names"] ?: @[]) { void *p = dlsym(RTLD_DEFAULT, n.UTF8String); Dl_info info; out[n] = p ? (dladdr(p, &info) ? [NSString stringWithFormat:@"%p %s", p, strrchr(info.dli_fname, '/') + 1] : @"yes") : @"no"; }
        return reply(out, nil);
    }
    // Test-lab: show agent states on a sidebar row. {"tab": Dia tab id, or "row": index, "set": {...}, "fields": true}
    // Dia's own agent signals on a tab row, written at their source so they survive every row rebuild.
    // {tab: Dia tab id or title, content, set:{isAgentWorking, isWaitingForUser, waitingQuestion, isAgentUnread, doneStickerCount, cursor}, push}
    if ([cmd isEqualToString:@"agentstatus"]) {
        NSView *row = tab ? (DPTabRowByID(tab, NULL) ?: DPTabRow(tab)) : nil;
        if (!row && [req[@"keep"] boolValue] && tab && DPScriptTabByID(tab)) {
            // A tab of a space that is not shown has no row yet. The keeper writes the signals when its row shows.
            DPKeepSignals(tab, req[@"set"] ?: @{}, req[@"content"], [req[@"endWithGroup"] boolValue]);
            return reply(@{ @"kept": DPSignalWants[tab] ?: [NSNull null], @"row": @NO }, nil);
        }
        if (!row) return reply(nil, @"no row");
        NSString *err = nil;
        NSDictionary *set = req[@"set"] ?: @{};
        NSDictionary *r = DPAgentStatusApply(row, set, req[@"content"], [req[@"push"] boolValue], &err);
        if (!r) return reply(nil, err);
        // keep: hold the signals on the row through Dia's own changes, such as its unread logic on select.
        if ([req[@"keep"] boolValue]) { NSString *tid = DPRowTabID(row) ?: tab; DPKeepSignals(tid, set, req[@"content"], [req[@"endWithGroup"] boolValue]); NSMutableDictionary *m = [r mutableCopy]; m[@"kept"] = DPSignalWants[tid] ?: [NSNull null]; r = m; }
        return reply(r, nil);
    }
    // The signals the core keeps on rows, by Dia tab id: {set, content, reasserts}.
    if ([cmd isEqualToString:@"keptsignals"]) return reply(DPSignalWants ?: @{}, nil);
    // The agent's cursor on the page, with Dia's own hand artwork, over the tab's web view.
    // {tab: Dia tab id, x, y (CSS pixels from the top left of the viewport), action: move|click|type|hide}
    if ([cmd isEqualToString:@"pagecursor"]) {
        if (!tab) return reply(nil, @"tab is required");
        NSString *action = req[@"action"] ?: @"move";
        if (!DPPageCursors) DPPageCursors = [NSMutableDictionary dictionary];
        if ([action isEqualToString:@"hide"]) {
            double r = DPPageCursorShow(tab, nil, NO); [DPPageCursors removeObjectForKey:tab];
            return reply(@{ @"hidden": @YES, @"shown": @(r >= 0) }, nil);
        }
        if (!DPHandImage(@"Pointing")) return reply(nil, @"no BrowserUseHand artwork in this Dia");
        NSDictionary *want = @{ @"x": req[@"x"] ?: @0, @"y": req[@"y"] ?: @0, @"action": action, @"at": NSDate.date };
        DPPageCursors[tab] = want;
        double secs = DPPageCursorShow(tab, want, YES);
        if (!DPPageCursorTimer) {
            DPPageCursorTimer = [NSTimer timerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) { DPPageCursorTick(); }];
            [NSRunLoop.mainRunLoop addTimer:DPPageCursorTimer forMode:NSRunLoopCommonModes];
        }
        // flight: seconds until the cursor arrives; the daemon waits that long before it sends the click.
        return reply(@{ @"shown": @(secs >= 0), @"flight": @(MAX(secs, 0)) }, nil);
    }
    // Test-lab: render the content pane of a shown tab, with the cursor where it is drawn now (mid-flight too).
    if ([cmd isEqualToString:@"panesnap"]) {
        if (!DPIsLab()) return reply(nil, @"panesnap works only in the lab Dia");
        NSView *host = tab ? DPShownWebHost(tab) : nil;
        if (!host) return reply(nil, @"that tab is not shown");
        NSView *pane = host; for (NSView *up = host; up; up = up.superview) if ([NSStringFromClass(up.class) hasSuffix:@"ContentPaneView"]) { pane = up; break; }
        NSView *cv = objc_getAssociatedObject(host, DPCursorViewKey);
        CALayer *hand = cv ? DPHandLayer(cv) : nil, *shown = hand.presentationLayer ?: hand;
        CGPoint pos = shown.position; CGRect rect = [cv convertRect:cv.bounds toView:pane];
        BOOL raw = [req[@"raw"] boolValue];  // raw: the cursor view's own layer tree, as Core Animation draws it
        if (raw && cv) {
            size_t w = (size_t)cv.bounds.size.width, hgt = (size_t)cv.bounds.size.height;
            CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
            CGContextRef g = CGBitmapContextCreate(NULL, w, hgt, 8, 0, cs, (CGBitmapInfo)kCGImageAlphaPremultipliedLast);
            CGContextSetRGBFillColor(g, 1, 1, 1, 1); CGContextFillRect(g, CGRectMake(0, 0, w, hgt));
            [cv.layer renderInContext:g];
            CGImageRef im = CGBitmapContextCreateImage(g);
            NSData *png = [[[NSBitmapImageRep alloc] initWithCGImage:im] representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
            CGImageRelease(im); CGContextRelease(g); CGColorSpaceRelease(cs);
            return reply(@{ @"written": @([png writeToFile:req[@"path"] atomically:YES]), @"boxFlipped": @(cv.layer.sublayers.firstObject.geometryFlipped), @"handFlipped": @(hand.contentsAreFlipped) }, nil);
        }
        // cacheDisplay draws the AppKit views but not the cursor's plain layers; those come next.
        NSBitmapImageRep *rep = [pane bitmapImageRepForCachingDisplayInRect:pane.bounds];
        [pane cacheDisplayInRect:pane.bounds toBitmapImageRep:rep];
        NSImage *img = [[NSImage alloc] initWithSize:pane.bounds.size];
        [img lockFocusFlipped:YES];
        [NSColor.whiteColor setFill]; NSRectFill(pane.bounds);
        // background: a page image (a CDP screenshot) for the web area, which Chromium draws outside AppKit.
        NSImage *bg = [req[@"background"] isKindOfClass:NSString.class] ? [[NSImage alloc] initWithContentsOfFile:req[@"background"]] : nil;
        [rep drawInRect:pane.bounds fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
        if (bg) [bg drawInRect:rect fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
        if (cv) {
            // The presentation tree: the cursor as Core Animation shows it now, mid-flight included.
            CGContextRef g = NSGraphicsContext.currentContext.CGContext;
            CGContextSaveGState(g);
            CGContextTranslateCTM(g, rect.origin.x, rect.origin.y + rect.size.height); CGContextScaleCTM(g, 1, -1);
            [(cv.layer.presentationLayer ?: cv.layer) renderInContext:g];
            CGContextRestoreGState(g);
        }
        [img unlockFocus];
        NSString *path = req[@"path"];
        if (![path hasPrefix:@"/private/tmp/"]) return reply(nil, @"path must be under /private/tmp");
        NSData *png = [[NSBitmapImageRep imageRepWithData:img.TIFFRepresentation] representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        return reply(@{ @"written": @([png writeToFile:path atomically:YES]), @"pane": NSStringFromRect(pane.bounds), @"web": NSStringFromRect(rect), @"cursor": hand ? NSStringFromPoint(pos) : @"none",
                        @"hitTest": cv ? NSStringFromClass([cv hitTest:NSMakePoint(pos.x, pos.y)].class ?: NSNull.class) : @"" }, nil);
    }
    if ([cmd isEqualToString:@"tabstate"]) {
        if (!DPIsLab() && [req[@"set"] count]) return reply(nil, @"tabstate sets values only in the lab Dia; it reads anywhere");
        NSView *row = tab ? (DPTabRowByID(tab, NULL) ?: DPTabRow(tab)) : DPAllTabRows()[MIN((NSUInteger)[req[@"row"] intValue], DPAllTabRows().count - 1)];
        if (!row) return reply(nil, @"no row");
        if ([req[@"fields"] boolValue]) return reply(DPSwiftStructFields(DPSwiftMetadata("5TabUI19TabContentViewModelC5StateV")), nil);
        NSString *err = nil;
        NSDictionary *r = DPTabStateSet(row, req[@"set"] ?: @{}, &err);
        if (r) { NSMutableDictionary *m = [r mutableCopy]; m[@"tabID"] = DPRowTabID(row) ?: [NSNull null]; r = m; }
        return r ? reply(r, nil) : reply(nil, err);
    }
    // Test-lab: render a view to a PNG in-process, with nothing on screen. {"what": "row"|"sidebar"|"window", "tab" or "row", "path", "scale"}
    if ([cmd isEqualToString:@"snap"]) {
        if (!DPIsLab()) return reply(nil, @"snap works only in the lab Dia");
        NSArray *rows = DPAllTabRows();
        NSView *row = req[@"tab"] ? DPTabRowByID(req[@"tab"], NULL) : rows.count ? rows[MIN((NSUInteger)[req[@"row"] intValue], rows.count - 1)] : nil;
        NSView *v = row;
        NSMutableArray *chain = [NSMutableArray array];
        if ([req[@"what"] isEqual:@"sidebar"]) {
            for (NSView *up = row; up; up = up.superview) { [chain addObject:[NSString stringWithFormat:@"%@ %.0fx%.0f", NSStringFromClass(up.class), up.bounds.size.width, up.bounds.size.height]]; if (up.bounds.size.width < 600 && up.bounds.size.height > 300) v = up; }
        }
        if (req[@"upto"]) for (NSView *up = row; up; up = up.superview) if ([NSStringFromClass(up.class) isEqual:req[@"upto"]]) { v = up; break; }  // first ancestor of that class
        if ([req[@"what"] isEqual:@"window"]) v = DPLabMainWindow().contentView;
        if (!v) return reply(nil, @"no view");
        [v layoutSubtreeIfNeeded];
        [v displayIfNeeded];
        NSBitmapImageRep *rep = [v bitmapImageRepForCachingDisplayInRect:v.bounds];
        [v cacheDisplayInRect:v.bounds toBitmapImageRep:rep];
        // The sidebar draws light content over a transparent, vibrant background: put it on a solid one.
        NSInteger pw = rep.pixelsWide, ph = rep.pixelsHigh;
        if (req[@"height"]) ph = MIN(ph, (NSInteger)([req[@"height"] doubleValue] * pw / v.bounds.size.width));
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGContextRef cg = CGBitmapContextCreate(NULL, pw, ph, 8, 0, cs, kCGImageAlphaPremultipliedLast);
        NSArray *bg = req[@"bg"] ?: @[ @0.16, @0.16, @0.17 ];
        CGContextSetRGBFillColor(cg, [bg[0] doubleValue], [bg[1] doubleValue], [bg[2] doubleValue], 1);
        CGContextFillRect(cg, CGRectMake(0, 0, pw, ph));
        CGContextDrawImage(cg, CGRectMake(0, ph - rep.pixelsHigh, rep.pixelsWide, rep.pixelsHigh), rep.CGImage);
        CGImageRef img = CGBitmapContextCreateImage(cg);
        NSData *png = [[[NSBitmapImageRep alloc] initWithCGImage:img] representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        CGImageRelease(img); CGContextRelease(cg); CGColorSpaceRelease(cs);
        NSString *path = req[@"path"];
        if (![path hasPrefix:@"/private/tmp/"] && ![path hasPrefix:@"/tmp/"]) return reply(nil, @"path must be under /private/tmp");
        BOOL ok = [png writeToFile:path atomically:YES];
        return reply(@{ @"written": @(ok), @"path": path, @"view": NSStringFromClass(v.class), @"size": NSStringFromSize(v.bounds.size), @"windowAlpha": @(v.window.alphaValue), @"chain": chain }, nil);
    }
    if ([cmd isEqualToString:@"viewtree"]) {  // test-lab diagnostic: a row's view and layer tree
        if (!DPIsLab()) return reply(nil, @"viewtree works only in the lab Dia");
        NSView *row = DPTabRowByID(req[@"tab"], NULL);
        if (!row) return reply(nil, @"no row");
        NSMutableArray *out = [NSMutableArray array];
        DPLabViewTree(row, 0, out);
        return reply(out, nil);
    }
    // Test-lab diagnostic: layout of a type, or of a field path inside TabContentViewModel.State.
    // A step "?" unwraps an Optional (its payload type is the first generic argument).
    // Read-only: the fields (name, offset, type) of the Swift structs whose closures the tab-store commands call.
    // Which features work in this Dia, and why any is off. {"layouts": true} adds the layout hashes to record.
    // {"layout": key} gives the text that a layout hash covers, to see what changed.
    if ([cmd isEqualToString:@"capabilities"]) return reply(req[@"layout"] ? DPLayoutText(DPLayoutMeta(req[@"layout"]), 4) : DPCapabilities([req[@"layouts"] boolValue]), nil);
    if ([cmd isEqualToString:@"typeinfo"]) {
        if (!DPIsLab()) return reply(nil, @"typeinfo works only in the lab Dia");
        NSArray *path = req[@"path"] ?: @[];
        const void *m = NULL;
        if (req[@"class"] || req[@"ptr"]) {  // a Swift class (by name, or the class of the object at ptr): the first path element is one of its stored fields
            Class c = req[@"ptr"] ? (DPLabHeapObject((void *)strtoull([req[@"ptr"] UTF8String], NULL, 16)) ? object_getClass((__bridge id)(void *)strtoull([req[@"ptr"] UTF8String], NULL, 16)) : nil) : NSClassFromString(req[@"class"]);
            if (!c) return reply(nil, @"no such class");
            if (!path.count) {  // every stored field, with its offset from the class metadata's field offset vector
                NSMutableArray *iv = [NSMutableArray array];
                const uint8_t *desc = *(const uint8_t **)((uint8_t *)(__bridge void *)c + 0x40), *fd = desc ? DPRel(desc + 16) : NULL;
                if (!fd) return reply(nil, @"no field descriptor");
                uint32_t nf = *(const uint32_t *)(desc + 36), fovo = *(const uint32_t *)(desc + 40);
                uint16_t recSize = *(const uint16_t *)(fd + 10); uint32_t nrec = *(const uint32_t *)(fd + 12);
                for (uint32_t i = 0; i < nrec && i < nf; i++) {
                    const char *nm = DPRel(fd + 16 + i * recSize + 8); if (!nm) continue;
                    const void *fm = DPClassFieldMeta(c, @(nm));
                    [iv addObject:[NSString stringWithFormat:@"%s @%lu %@ size=%zu", nm, ((uintptr_t *)(__bridge void *)c)[fovo + i], DPTypeName(fm), DPSwiftSize(fm)]];
                }
                return reply(@{ @"class": DPTypeName((__bridge void *)c), @"ivars": iv }, nil);
            }
            m = DPClassFieldMeta(c, path[0]); path = [path subarrayWithRange:NSMakeRange(1, path.count - 1)];
        } else m = DPSwiftMetadata([req[@"type"] ?: @"5TabUI19TabContentViewModelC5StateV" UTF8String]);
        for (NSString *k in path) m = [k isEqual:@"?"] ? (m ? ((const void **)m)[2] : NULL) : DPFieldTypeMeta(m, k);
        return reply(DPTypeInfo(m), nil);
    }
    if ([cmd isEqualToString:@"scanptr"]) {
        if (!DPIsLab()) return reply(nil, @"scanptr works only in the lab Dia");
        uintptr_t v = strtoull([req[@"value"] UTF8String], NULL, 16) + ([req[@"dia"] boolValue] ? DPDiaSlide() : 0);
        return reply(@{ @"value": [NSString stringWithFormat:@"0x%lx", v], @"hits": DPLabScan(v, [req[@"limit"] intValue] ?: 20) }, nil);
    }
    if ([cmd isEqualToString:@"hookrestore"]) {
        if (!DPIsLab()) return reply(nil, @"hookrestore works only in the lab Dia");
        uintptr_t orig = 0x102578368 - 0x100000000 + 0x100000000 + DPDiaSlide();
        NSMutableArray *done = [NSMutableArray array];
        for (NSString *h in req[@"slots"] ?: @[]) {
            uintptr_t *slot = (uintptr_t *)strtoull(h.UTF8String, NULL, 16);
            uintptr_t want = [req[@"undo"] boolValue] ? (uintptr_t)DPRestoreHook : orig, put = [req[@"undo"] boolValue] ? orig : (uintptr_t)DPRestoreHook;
            if (DPLabWord(slot) != want) { [done addObject:[NSString stringWithFormat:@"%@ skipped", h]]; continue; }
            DPRestoreOrig = (DPRestoreFn)orig;
            *slot = put;
            [done addObject:[NSString stringWithFormat:@"%@ %@", h, [req[@"undo"] boolValue] ? @"restored" : @"hooked"]];
        }
        return reply(@{ @"slots": done }, nil);
    }
    if ([cmd isEqualToString:@"restorelog"]) { NSArray *l = DPRestoreLog ?: @[]; if ([req[@"clear"] boolValue]) DPRestoreLog = nil; return reply(l, nil); }
    // Test-lab diagnostic: raw words at an address, read safely, and its class chain. Lab only.
    if ([cmd isEqualToString:@"peek"]) {
        if (!DPIsLab()) return reply(nil, @"peek works only in the lab Dia");
        uintptr_t a = strtoull([req[@"addr"] UTF8String], NULL, 16);
        NSMutableArray *w = [NSMutableArray array];
        for (int i = 0; i < [req[@"n"] intValue] && i < 64; i++) { uintptr_t x = DPLabWord((void *)(a + 8 * i)); id o = DPLabHeapObject((void *)x); [w addObject:[NSString stringWithFormat:@"+%d 0x%lx%@", 8 * i, x, o ? [@" " stringByAppendingString:NSStringFromClass(object_getClass(o))] : @""]]; }
        uintptr_t isa = DPLabWord((void *)a) & 0x0000000ffffffff8ULL, meta = DPLabWord((void *)isa) & 0x0000000ffffffff8ULL, root = DPLabWord((void *)meta) & 0x0000000ffffffff8ULL;
        Dl_info info; NSString *img = dladdr((void *)isa, &info) && info.dli_sname ? @(info.dli_sname) : @"";
        return reply(@{ @"words": w, @"isa": [NSString stringWithFormat:@"0x%lx %@", isa, img], @"meta": [NSString stringWithFormat:@"0x%lx", meta], @"root": [NSString stringWithFormat:@"0x%lx", root],
                        @"rootNS": [NSString stringWithFormat:@"%p", (__bridge void *)object_getClass(NSObject.class)], @"rootSwift": [NSString stringWithFormat:@"%p", (__bridge void *)object_getClass(objc_getClass("_TtCs12_SwiftObject"))] }, nil);
    }
    // Test-lab helper: hide every lab window and stop the lab Dia from activating. Refused in the user's Dia.
    if ([cmd isEqualToString:@"labquiet"]) {
        if (!DPIsLab()) return reply(nil, @"labquiet works only in the lab Dia");
        DPLabQuiet = YES;
        NSMutableArray *hid = [NSMutableArray array];
        for (NSWindow *w in NSApp.windows) if (DPIsKind(w, DPDiaWindow)) { DPHide(w); [hid addObject:@(w.windowNumber)]; }
        // A lab started with `open -j` is a hidden app, and Dia then lists no windows. Unhide it
        // without activation: every window is already at alpha 0 and deaf to the mouse.
        BOOL wasHidden = NSApp.isHidden;
        if (wasHidden && [req[@"unhide"] boolValue]) [NSApp unhideWithoutActivation];
        return reply(@{ @"hidden": hid, @"appWasHidden": @(wasHidden) }, nil);
    }
    // Lab only: show the lab windows again, for a recording. The lab hides them from launch.
    // Pick the windows while the lab is still quiet: the legacy search in DPAgentWindow would
    // otherwise take a hidden lab window for the agent window.
    if ([cmd isEqualToString:@"labshow"]) {
        if (!DPIsLab()) return reply(nil, @"labshow works only in the lab Dia");
        NSString *saved = DPSavedAgentID();
        NSMutableArray<NSWindow *> *pick = [NSMutableArray array];
        for (NSWindow *w in NSApp.windows) if (DPIsKind(w, DPDiaWindow) && !(saved && [w.identifier isEqual:saved])) [pick addObject:w];
        for (NSWindow *w in pick) if (w == objc_getAssociatedObject(NSApp, DPAgentWindowKey)) objc_setAssociatedObject(NSApp, DPAgentWindowKey, nil, OBJC_ASSOCIATION_RETAIN);
        DPLabQuiet = NO;
        NSMutableArray *shown = [NSMutableArray array];
        // offscreen: put the window left of the display, so screen captures work while nothing shows on screen.
        BOOL offscreen = [req[@"offscreen"] boolValue];
        for (NSWindow *w in pick) {
            if (offscreen) [w setFrame:NSMakeRect(-3000, 40, 890, 1040) display:YES];
            w.alphaValue = 1; w.ignoresMouseEvents = NO; w.excludedFromWindowsMenu = NO;
            if (offscreen) [w orderBack:nil]; else [w orderFrontRegardless];
            [shown addObject:@{ @"window": @(w.windowNumber), @"frame": NSStringFromRect(w.frame) }];
        }
        return reply(@{ @"shown": shown }, nil);
    }
    // Diagnostic: the Swift fields and ivars of the scripting tab, space and window objects for a tab id.
    if ([cmd isEqualToString:@"scriptfields"]) {
        id sw = nil, p = nil, t = nil;
        for (id x in [NSApp valueForKey:@"appleScriptWindows"]) for (id q in [x valueForKey:@"appleScriptProfiles"]) for (id y in [q valueForKey:@"appleScriptTabs"]) if ([[y valueForKey:@"tabId"] isEqual:req[@"tab"]]) { sw = x; p = q; t = y; }
        if (!t) return reply(nil, @"no such tab");
        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        NSDictionary *objs = @{ @"tab": t, @"space": p, @"window": sw };
        for (NSString *k in objs) {
            id o = objs[k];
            NSString *fields = @"";
            if ([o respondsToSelector:sel_registerName("_safeSwiftDebugPrintAllFields")]) fields = [((id (*)(id, SEL))objc_msgSend)(o, sel_registerName("_safeSwiftDebugPrintAllFields")) description] ?: @"";
            NSMutableArray *ivars = [NSMutableArray array];
            for (Class c = [o class]; c && c != NSObject.class; c = class_getSuperclass(c)) {
                unsigned n = 0; Ivar *iv = class_copyIvarList(c, &n);
                for (unsigned i = 0; i < n; i++) [ivars addObject:[NSString stringWithFormat:@"%s %s +%td", ivar_getName(iv[i]), ivar_getTypeEncoding(iv[i]) ?: "", ivar_getOffset(iv[i])]];
                free(iv);
            }
            out[k] = @{ @"class": NSStringFromClass([o class]), @"size": @(class_getInstanceSize([o class])), @"fields": fields, @"ivars": ivars };
        }
        return reply(out, nil);
    }
    // Experiment: show a tab of one window in another window. It copies the target window's
    // WindowID into the scripting tab object, calls focus:, and puts the old value back.
    if ([cmd isEqualToString:@"focusin"]) {
        id t = nil, target = nil;
        for (id x in [NSApp valueForKey:@"appleScriptWindows"]) {
            if ([[x valueForKey:@"windowId"] isEqual:req[@"window"]]) target = x;
            for (id q in [x valueForKey:@"appleScriptProfiles"]) for (id y in [q valueForKey:@"appleScriptTabs"]) if ([[y valueForKey:@"tabId"] isEqual:req[@"tab"]]) t = y;
        }
        if (!t || !target) return reply(nil, @"no such tab or window");
        Ivar tw = class_getInstanceVariable([t class], "windowID"), ww = class_getInstanceVariable([target class], "windowID");
        if (!tw || !ww) return reply(nil, @"no windowID ivar");
        uint8_t *tp = (uint8_t *)(__bridge void *)t + ivar_getOffset(tw), *wp = (uint8_t *)(__bridge void *)target + ivar_getOffset(ww);
        uint8_t saved[16]; memcpy(saved, tp, 16); memcpy(tp, wp, 16);
        DPAgentAction = YES;
        DPFocusScript(t);
        memcpy(tp, saved, 16);
        DPAfter(1.0, ^{ DPAgentAction = NO; reply(@{ @"done": @YES }, nil); });
        return;
    }
    // Diagnostic: the delegate of a scripting tab, with the addresses of its protocol witnesses.
    if ([cmd isEqualToString:@"tabdelegate"]) {
        id t = nil;
        for (id x in [NSApp valueForKey:@"appleScriptWindows"]) for (id q in [x valueForKey:@"appleScriptProfiles"]) for (id y in [q valueForKey:@"appleScriptTabs"]) if ([[y valueForKey:@"tabId"] isEqual:req[@"tab"]]) t = y;
        if (!t) return reply(nil, @"no such tab");
        Ivar dv = class_getInstanceVariable([t class], "delegate");
        uint8_t *base = (uint8_t *)(__bridge void *)t + ivar_getOffset(dv);
        void *(*loadStrong)(void *) = dlsym(RTLD_DEFAULT, "swift_unknownObjectWeakLoadStrong");
        void (*release)(void *) = dlsym(RTLD_DEFAULT, "swift_unknownObjectRelease");
        void *obj = loadStrong(base);
        void **wt = *(void ***)(base + 8);
        NSMutableArray *ws = [NSMutableArray array];
        Dl_info info;
        for (int i = 0; i < 8 && wt; i++) { if (dladdr(wt[i], &info) && strstr(info.dli_fname, "/Dia")) [ws addObject:[NSString stringWithFormat:@"%d 0x%lx", i, (uintptr_t)wt[i] - (uintptr_t)info.dli_fbase]]; else [ws addObject:[NSString stringWithFormat:@"%d %p", i, wt ? wt[i] : NULL]]; }
        NSString *cls = obj ? NSStringFromClass(object_getClass((__bridge id)obj)) : @"nil";
        if (obj) release(obj);
        return reply(@{ @"class": cls, @"witnesses": ws }, nil);
    }
    // Test-lab helper: set a tab's URL, show a tab or a space, or open a new tab, through Dia's
    // scripting model and menus. Refused in the user's Dia.
    if ([cmd isEqualToString:@"labdo"]) {
        if (!DPIsLab()) return reply(nil, @"labdo works only in the lab Dia");
        NSString *op = req[@"op"];
        id sw = nil, p = nil, t = nil;
        for (id x in [NSApp valueForKey:@"appleScriptWindows"]) for (id q in [x valueForKey:@"appleScriptProfiles"]) for (id y in [q valueForKey:@"appleScriptTabs"]) if ([[y valueForKey:@"tabId"] isEqual:req[@"tab"]]) { sw = x; p = q; t = y; }
        if (req[@"tab"] && !t) return reply(nil, @"no such tab");
        if ([op isEqualToString:@"seturl"]) { @try { [t setValue:req[@"url"] forKey:@"URL"]; } @catch (NSException *e) { return reply(nil, e.reason); } return reply(@{ @"done": @YES }, nil); }
        if ([op isEqualToString:@"focus"]) { DPFocusScript(t); return reply(@{ @"done": @YES }, nil); }
        if ([op isEqualToString:@"space"]) {
            for (id x in [NSApp valueForKey:@"appleScriptWindows"]) for (id q in [x valueForKey:@"appleScriptProfiles"]) if ([[q valueForKey:@"name"] isEqual:req[@"space"]]) { DPFocusScript(q); return reply(@{ @"done": @YES }, nil); }
            return reply(nil, @"no such space");
        }
        if ([op isEqualToString:@"menu"]) {
            NSMenuItem *item = DPMainMenuItem(req[@"menu"], req[@"item"]);
            if (!item.enabled) return reply(nil, @"no such menu item, or it is off");
            [NSApp sendAction:item.action to:item.target from:item];
            return reply(@{ @"done": @YES }, nil);
        }
        if ([op isEqualToString:@"newtab"]) {  // the scripting "make new tab" in a space of the first window
            id dest = nil;
            for (id q in [[[NSApp valueForKey:@"appleScriptWindows"] firstObject] valueForKey:@"appleScriptProfiles"]) if ([[q valueForKey:@"name"] isEqual:req[@"space"]]) dest = q;
            if (!dest) return reply(nil, @"no such space");
            id r = nil; NSString *exc = nil;
            DPAgentAction = YES;
            @try { r = ((id (*)(id, SEL, Class, id, id, id))objc_msgSend)(dest, sel_registerName("newScriptingObjectOfClass:forValueForKey:withContentsValue:properties:"), objc_getClass("DiaAppleScriptTab"), @"appleScriptTabs", nil, @{ @"URL": req[@"url"] ?: @"https://example.com/" }); }
            @catch (NSException *e) { exc = e.reason ?: e.name; }
            DPAfter(1.0, ^{ DPAgentAction = NO; reply(@{ @"tab": [r respondsToSelector:@selector(tabId)] ? [r valueForKey:@"tabId"] : (r ? [r description] : @"nil"), @"exception": exc ?: @"" }, nil); });
            return;
        }
        if ([op isEqualToString:@"layout"]) {  // the window's scripting "tab layout": tabStrip or sidebar
            id w = [[NSApp valueForKey:@"appleScriptWindows"] firstObject];
            @try { [w setValue:req[@"layout"] forKey:@"tabLayout"]; } @catch (NSException *e) { return reply(nil, e.reason); }
            return reply(@{ @"layout": [w valueForKey:@"tabLayout"] ?: @"" }, nil);
        }
        if ([op isEqualToString:@"move"]) {  // the scripting "move" command, in-process: tab to another space of its window
            id dest = nil;
            for (id q in [sw valueForKey:@"appleScriptProfiles"]) if ([[q valueForKey:@"name"] isEqual:req[@"space"]]) dest = q;
            if (!t || !dest) return reply(nil, @"no such tab or space");
            NSScriptCommand *c = [[NSScriptCommand alloc] init];
            c.arguments = @{ @"destination": dest };
            id r = nil; NSString *exc = nil;
            DPAgentAction = YES;
            @try { r = ((id (*)(id, SEL, id))objc_msgSend)(t, sel_registerName("moveToProfile:"), c); } @catch (NSException *e) { exc = e.reason ?: e.name; }
            DPAfter(1.0, ^{ DPAgentAction = NO; reply(@{ @"result": r ? [r description] : @"nil", @"exception": exc ?: @"", @"errorNumber": @(c.scriptErrorNumber), @"errorString": c.scriptErrorString ?: @"" }, nil); });
            return;
        }
        if ([op isEqualToString:@"quit"]) { reply(@{ @"quitting": @YES }, nil); DPAfter(0.3, ^{ [NSApp terminate:nil]; }); return; }
        return reply(nil, @"unknown op");
    }
    // Test-lab helper: list or run a main-menu item by its title path, such as ["Window", "Work"].
    // Each level gets menuNeedsUpdate first, because Dia fills some submenus late. Refused in the user's Dia.
    if ([cmd isEqualToString:@"labmenu"]) {
        if (!DPIsLab()) return reply(nil, @"labmenu works only in the lab Dia");
        NSMenu *menu = NSApp.mainMenu; NSMenuItem *item = nil;
        for (NSString *title in req[@"path"] ?: @[]) {
            if ([menu.delegate respondsToSelector:@selector(menuNeedsUpdate:)]) [menu.delegate menuNeedsUpdate:menu];
            [menu update];
            item = nil;
            for (NSMenuItem *i in menu.itemArray) if ([i.title isEqualToString:title]) { item = i; break; }
            if (!item) return reply(nil, [NSString stringWithFormat:@"no item %@", title]);
            menu = item.submenu;
        }
        if ([req[@"run"] boolValue]) {
            if (!item || item.submenu) return reply(nil, @"path must end at a leaf item");
            DPAgentAction = YES;
            DPRunItem(item);
            DPAfter(1.0, ^{ DPAgentAction = NO; reply(@{ @"ran": item.title }, nil); });
            return;
        }
        if (!menu) return reply(nil, @"no submenu there");
        if ([menu.delegate respondsToSelector:@selector(menuNeedsUpdate:)]) [menu.delegate menuNeedsUpdate:menu];
        [menu update];
        NSMutableArray *out = [NSMutableArray array];
        for (NSMenuItem *i in menu.itemArray) if (!i.isSeparatorItem)
            [out addObject:[NSString stringWithFormat:@"%@%@ enabled=%d%@", i.title, i.submenu ? @" >" : @"", i.enabled, i.state ? @" checked" : @""]];
        return reply(out, nil);
    }
    // Test-lab diagnostic: the function and context of closure fields of a cached dependency value.
    // {"type": "ADKClient.ADKClient", "offsets": [176, ...]} -> unslid function address and context class.
    if ([cmd isEqualToString:@"depfield"]) {
        if (!DPIsLab()) return reply(nil, @"depfield works only in the lab Dia");
        uint8_t *v = DPLabCachedDependency(req[@"type"] ?: @"ADKClient.ADKClient");
        if (!v) return reply(nil, @"dependency not in the cache");
        NSMutableArray *out = [NSMutableArray array];
        for (NSNumber *o in req[@"offsets"] ?: @[]) {
            uintptr_t fn = DPLabWord(v + o.unsignedLongValue), ctx = DPLabWord(v + o.unsignedLongValue + 8);
            id c = DPLabHeapObject((void *)ctx);
            [out addObject:[NSString stringWithFormat:@"@%@ fn=0x%lx ctx=0x%lx %@", o, fn - DPDiaSlide(), ctx, c ? NSStringFromClass(object_getClass(c)) : @""]];
        }
        return reply(@{ @"value": [NSString stringWithFormat:@"%p", v], @"fields": out }, nil);
    }
    // Test-lab diagnostic: the parameter types (with layout) and the result type of a function-typed field.
    // {"type": mangled struct name, "field": name}. Function metadata: kind, flags, result, then parameter types.
    if ([cmd isEqualToString:@"fntype"]) {
        if (!DPIsLab()) return reply(nil, @"fntype works only in the lab Dia");
        const void *tm = DPSwiftMetadata([req[@"type"] ?: @"9ADKClientAAV" UTF8String]);
        for (NSString *k in req[@"path"] ?: @[]) tm = DPFieldTypeMeta(tm, k);  // field types to walk first
        const void *fm = DPFieldTypeMeta(tm, req[@"field"]);
        if (!fm) return reply(nil, @"no such field");
        uintptr_t kind = *(uintptr_t *)fm, flags = ((uintptr_t *)fm)[1];
        if (kind != 0x302) return reply(@{ @"kind": @(kind), @"type": DPTypeName(fm) }, nil);
        NSMutableArray *params = [NSMutableArray array];
        for (uintptr_t i = 0; i < (flags & 0xffff); i++) [params addObject:DPTypeInfo(((const void **)fm)[3 + i])];
        return reply(@{ @"type": DPTypeName(fm), @"flags": [NSString stringWithFormat:@"0x%lx", flags], @"result": DPTypeInfo(((const void **)fm)[2]), @"params": params }, nil);
    }
    // Test-lab: calls read-only closures of the live ADKClient. {"op": "contexts"} or
    // {"op": "browsers"|"webcontents", "window": window id}. Results are raw words with decoded strings.
    if ([cmd isEqualToString:@"adkcall"]) {
        if (!DPIsLab()) return reply(nil, @"adkcall works only in the lab Dia");
        NSString *op = req[@"op"]; void *fn = NULL, *ctx = NULL;
        if ([op isEqualToString:@"contexts"]) {
            if (!DPLabADKField(@"allBrowserContextIDs", &fn, &ctx)) return reply(nil, @"no field");
            uint8_t *arr = ((DPFnVoid)fn)(ctx);
            long n = (long)DPLabWord(arr + 16); NSMutableArray *out = [NSMutableArray array];
            for (long i = 0; i < n && i < 20; i++) [out addObject:DPLabWordsDesc(arr + 32 + 40 * i, 5)];
            return reply(out, nil);
        }
        if ([op isEqualToString:@"browsers"] || [op isEqualToString:@"webcontents"]) {
            if (!DPLabADKField([op isEqualToString:@"browsers"] ? @"browsersForWindowID" : @"_getWebContentsByWindowID", &fn, &ctx)) return reply(nil, @"no field");
            DPSwiftStr w = DPSwiftString(req[@"window"]);
            uint8_t *arr = ((DPFnStr)fn)(w.a, w.b, ctx);
            long n = (long)DPLabWord(arr + 16); NSMutableArray *out = [NSMutableArray array];
            for (long i = 0; i < n && i < 40; i++) {
                id o = DPLabHeapObject((void *)DPLabWord(arr + 32 + 16 * i));
                [out addObject:o ? DPLabDescribe(o, [req[@"desc"] boolValue]) : @"nil"];
            }
            return reply(out, nil);
        }
        // ensureWebContentsCreated(frame, windowID, contextID, tabSessionID?, configuration) -> AnyPublisher.
        // {"frame": content pane id, "window": window id, "profile": context profile dir ("" = Default),
        //  "session": optional TabSessionID number, "foreground": bool}. The contextID comes from allBrowserContextIDs.
        if ([op isEqualToString:@"ensure"]) {
            void *cfn = NULL, *cctx = NULL;
            if (!DPLabADKField(@"allBrowserContextIDs", &cfn, &cctx) || !DPLabADKField(@"_ensureWebContentsCreated", &fn, &ctx)) return reply(nil, @"no field");
            uint8_t *arr = ((DPFnVoid)cfn)(cctx);  // kept (+1) so the context strings stay alive
            long n = (long)DPLabWord(arr + 16); uint8_t *cid = NULL;
            for (long i = 0; i < n; i++) {
                uint8_t *c = arr + 32 + 40 * i;
                NSString *dir = DPLabSwiftStr(DPLabWord(c + 8), DPLabWord(c + 16)) ?: @"";
                if ([dir isEqualToString:req[@"profile"] ?: @""]) cid = c;
            }
            if (!cid) return reply(nil, @"no such context");
            uint8_t config[40] = { 0 };
            config[0] = [req[@"foreground"] boolValue];
            config[32] = 1;  // forcedViewSize: Optional<CGSize>.none
            typedef void *(*EnsureFn)(uint64_t, uint64_t, uint64_t, uint64_t, void *, uint64_t, uint64_t, void *, __attribute__((swift_context)) void *) __attribute__((swiftcall));
            DPSwiftStr f = DPSwiftString(req[@"frame"]), w = DPSwiftString(req[@"window"]);
            BOOL hasSession = [req[@"session"] isKindOfClass:NSNumber.class];
            void *pub = ((EnsureFn)fn)(f.a, f.b, w.a, w.b, cid, hasSession ? [req[@"session"] unsignedLongLongValue] : 0, hasSession ? 0 : 1, config, ctx);
            id po = DPLabHeapObject(pub);
            const void *fm = DPFieldTypeMeta(DPSwiftMetadata("9ADKClientAAV"), @"_ensureWebContentsCreated");
            NSString *sub = [req[@"subscribe"] boolValue] && fm ? DPSinkCreationResult(pub, ((const void **)fm)[2]) : @"not subscribed";
            return reply(@{ @"publisher": [NSString stringWithFormat:@"%p %@", pub, po ? NSStringFromClass(object_getClass(po)) : @""], @"sink": sub }, nil);
        }
        // {"op": "wc", "frame"}: the ArcWebContents behind a frame (getWebContents), with url, session id and
        // its navigationController's class and methods. With "call" (a selector taking one NSURL) and "url", calls it.
        if ([op isEqualToString:@"wc"]) {
            if (!DPLabADKField(@"getWebContents", &fn, &ctx)) return reply(nil, @"no field");
            typedef struct { void *obj, *wt; } DPExist;
            typedef DPExist (*GetFn)(uint64_t, uint64_t, __attribute__((swift_context)) void *) __attribute__((swiftcall));
            DPSwiftStr f = DPSwiftString(req[@"frame"]);
            DPExist e = ((GetFn)fn)(f.a, f.b, ctx);
            id wc = DPLabHeapObject(e.obj);
            if (!wc) return reply(nil, @"no web content for that frame");
            id web = DPSwiftValue(wc, @"webView");
            id nav = [web respondsToSelector:@selector(navigationController)] ? [web valueForKey:@"navigationController"] : nil;
            NSMutableArray *ms = [NSMutableArray array];
            unsigned k = 0; Method *list = nav ? class_copyMethodList(object_getClass(nav), &k) : NULL;
            for (unsigned i = 0; i < k; i++) [ms addObject:NSStringFromSelector(method_getName(list[i]))];
            free(list);
            NSString *called = @"";
            if (req[@"call"] && req[@"url"]) {
                id target = [req[@"on"] isEqual:@"web"] ? web : nav;
                SEL sel = NSSelectorFromString(req[@"call"]);
                if (![target respondsToSelector:sel]) return reply(nil, @"target does not respond to that selector");
                NSUInteger colons = [[req[@"call"] componentsSeparatedByString:@":"] count] - 1;
                @try {
                    if (colons == 2) ((void (*)(id, SEL, id, id))objc_msgSend)(target, sel, [NSURL URLWithString:req[@"url"]], nil);  // load:initiatorOrigin:
                    else ((void (*)(id, SEL, id))objc_msgSend)(target, sel, [NSURL URLWithString:req[@"url"]]);
                    called = req[@"call"];
                }
                @catch (NSException *x) { called = [NSString stringWithFormat:@"exception %@", x.reason]; }
            }
            return reply(@{ @"webContent": NSStringFromClass(object_getClass(wc)), @"web": web ? [web description] : @"nil",
                            @"url": [web respondsToSelector:@selector(url)] ? ([[web valueForKey:@"url"] absoluteString] ?: @"") : @"",
                            @"navClass": nav ? NSStringFromClass(object_getClass(nav)) : @"nil", @"navMethods": ms, @"called": called }, nil);
        }
        if ([op isEqualToString:@"frames"]) {  // allWebContents: [WebContentFrameIdentifier: WebContentFrame]
            if (!DPLabADKField(@"allWebContents", &fn, &ctx)) return reply(nil, @"no field");
            uint8_t *st = ((DPFnVoid)fn)(ctx);
            const void *vm = DPSwiftMetadata("9ADKClient15WebContentFrameV");
            size_t stride = vm ? *(size_t *)((uint8_t *)((void **)vm)[-1] + 0x48) : 0;
            int8_t scale = 0; DPLabRead(st + 32, &scale, 1);
            uint8_t *keys = (uint8_t *)DPLabWord(st + 48), *vals = (uint8_t *)DPLabWord(st + 56);
            NSMutableArray *out = [NSMutableArray array];
            for (long b = 0; scale >= 0 && scale < 20 && b < (1L << scale); b++) {
                if (!(DPLabWord(st + 64 + 8 * (b / 64)) & (1ULL << (b % 64)))) continue;
                NSString *k = DPLabSwiftStr(DPLabWord(keys + 16 * b), DPLabWord(keys + 16 * b + 8));
                [out addObject:@{ @"key": k ?: @"?", @"value": stride ? DPLabWordsDesc(vals + stride * b, stride / 8) : @[] }];
            }
            return reply(@{ @"frameType": vm ? DPTypeInfo(vm) : @"?", @"frames": out }, nil);
        }
        return reply(nil, @"unknown op");
    }
    // Test-lab diagnostic: the layout of a stored field's type in an object reached by walk. {"root", "tab", "path", "field"}
    if ([cmd isEqualToString:@"objtype"]) {
        if (!DPIsLab()) return reply(nil, @"objtype works only in the lab Dia");
        id obj = DPLabRoot(req[@"root"], req[@"tab"]);
        for (NSString *k in req[@"path"] ?: @[]) obj = DPLabStep(obj, k);
        if (!obj) return reply(nil, @"nil object");
        return reply(DPTypeInfo(DPFieldTypeMeta((__bridge const void *)object_getClass(obj), req[@"field"])), nil);
    }
    // Test-lab: a tab's TabModel through TabQueryUtilities._tab of a WindowBrowserContextController.
    // {"tab": Dia tab id, "ctl": index in windowBrowserContextControllers}. Shows the content panes' ids and tabSessionIDs.
    if ([cmd isEqualToString:@"tabmodel"]) {
        if (!DPIsLab()) return reply(nil, @"tabmodel works only in the lab Dia");
        id ctl = DPSpaceCtl(req);
        Ivar iv = ctl ? class_getInstanceVariable(object_getClass(ctl), "tabQueryUtilities") : NULL;
        if (!iv) return reply(nil, @"no controller");
        uint8_t *q = (uint8_t *)(__bridge void *)ctl + ivar_getOffset(iv);
        typedef void (*TabFn)(__attribute__((swift_indirect_result)) void *, uint64_t, uint64_t, __attribute__((swift_context)) void *) __attribute__((swiftcall));
        TabFn fn = (TabFn)DPFnAt(q, @"Q._tab"); void *fctx = DPCtxAt(q, @"Q._tab");
        if (!fn || ![req[@"tab"] isKindOfClass:NSString.class]) return reply(nil, @"bad tab id");
        DPSwiftStr tid = DPSwiftString(req[@"tab"]);  // Identifier<TabModel> wraps a String
        uint8_t *res = calloc(1, 1024);
        fn(res, tid.a, tid.b, fctx);
        NSMutableDictionary *out = [@{ @"model": DPLabWordsDesc(res, 38) } mutableCopy];
        NSMutableArray *arrays = [NSMutableArray array];
        for (int i = 0; i < 6; i++) {
            uint8_t *a = (uint8_t *)DPLabWord(res + 16 + 8 * i);
            id o = DPLabHeapObject(a);
            if (!o || ![NSStringFromClass(object_getClass(o)) containsString:@"ArrayStorage"]) continue;
            long n = (long)DPLabWord(a + 16);
            [arrays addObject:@{ @"word": @(i), @"class": NSStringFromClass(object_getClass(o)), @"count": @(n), @"first": n ? DPLabWordsDesc(a + 32, 32) : @[] }];
        }
        out[@"arrays"] = arrays;
        free(res);  // leaks the copied model's references on purpose: lab only
        return reply(out, nil);
    }
    if ([cmd isEqualToString:@"ensurelog"]) return reply(DPEnsureLog ?: @[], nil);
    // Test-lab: makes a new Recents tab in any space of the first window through Dia's own tab store,
    // TabStoreUtilities._createTab(TabModel, InsertionLocation), on that space's WindowBrowserContextController.
    // {"from": a tab id in that space to copy, "space": space name, "url"}. The copy gets a new tab id, a new
    // content pane id, the url, and no TabSessionID. Old references in the copy are leaked on purpose (lab only).
    if ([cmd isEqualToString:@"createtab"]) {
        NSString *ferr = nil;
        if (!DPIsLab()) return reply(nil, @"createtab works only in the lab Dia");
        if (!DPFeature(@"lab.createtab", &ferr)) return reply(nil, ferr);
        id sw = DPScriptWindowFor(req), prof = nil;
        for (id q in [sw valueForKey:@"appleScriptProfiles"]) if ([[q valueForKey:@"name"] isEqual:req[@"space"]]) prof = q;
        Ivar spv = prof ? class_getInstanceVariable(object_getClass(prof), "spaceID") : NULL;  // SpaceID wraps a String
        uint8_t *pb = (uint8_t *)(__bridge void *)prof;
        NSString *spaceID = spv ? DPLabSwiftStr(DPLabWord(pb + ivar_getOffset(spv)), DPLabWord(pb + ivar_getOffset(spv) + 8)) : nil, *windowID = [sw valueForKey:@"windowId"];
        if (![spaceID isKindOfClass:NSString.class] || !windowID) return reply(nil, @"no such space");
        id ctls = DPCtlsOf(DPSpaceWindowFor(req));
        typedef void (*TabFn)(__attribute__((swift_indirect_result)) void *, uint64_t, uint64_t, __attribute__((swift_context)) void *) __attribute__((swiftcall));
        uint8_t *model = calloc(1, 1024); id ctl = nil;
        for (int i = 0; i < 8 && !ctl; i++) {
            id c = DPLabStep(ctls, [NSString stringWithFormat:@"{%d", i]);
            Ivar qv = c ? class_getInstanceVariable(object_getClass(c), "tabQueryUtilities") : NULL;
            if (!qv) continue;
            uint8_t *q = (uint8_t *)(__bridge void *)c + ivar_getOffset(qv);
            memset(model, 0, 1024);
            if (DPQueryTab(q, req[@"from"], model)) ctl = c;
        }
        if (!ctl) { free(model); return reply(nil, @"no controller knows that tab"); }
        // New content pane: a copy of the first pane, with a new id, the url, and no TabSessionID.
        const void *paneMeta = DPSwiftMetadata("9TabModels19TabContentPaneModelV");
        size_t stride = *(size_t *)((uint8_t *)((void **)paneMeta)[-1] + 0x48);
        void *(*alloc)(const void *, size_t, size_t) = dlsym(RTLD_DEFAULT, "swift_allocObject");
        uint8_t *oldKeys = (uint8_t *)DPLabWord(model + 48), *oldVals = (uint8_t *)DPLabWord(model + 56);
        if (!oldKeys || !oldVals || DPLabWord(oldVals + 16) < 1) { free(model); return reply(nil, @"tab has no content pane"); }
        if ([req[@"dry"] boolValue]) {  // Shows the URL words of the source pane and of the new URL, and writes nothing.
            struct { void *a, *b; } u = { 0 };
            DPSwiftURL([NSURL URLWithString:req[@"url"] ?: @"https://example.org/"], (DPURLValue *)&u);
            NSString *(^w)(void *) = ^(void *p) { Dl_info di = { 0 }; dladdr(p, &di); return [NSString stringWithFormat:@"%p %s %s", p, di.dli_fname ? strrchr(di.dli_fname, '/') + 1 : "-", di.dli_sname ?: "-"]; };
            void *oa = (void *)DPLabWord(oldVals + 48), *ob = (void *)DPLabWord(oldVals + 56);
            free(model);
            return reply(@{ @"old": @[ w(oa), w(ob), NSStringFromClass(object_getClass((__bridge id)oa)) ?: @"?" ], @"new": @[ w(u.a), w(u.b), NSStringFromClass(object_getClass((__bridge id)u.a)) ?: @"?" ] }, nil);
        }
        NSString *paneID = NSUUID.UUID.UUIDString, *tabID = NSUUID.UUID.UUIDString;
        uint8_t *keys = alloc(*(void **)oldKeys, 32 + 16, 7);
        *(uint64_t *)(keys + 16) = 1; *(uint64_t *)(keys + 24) = 2;
        DPSwiftStr ps = DPSwiftString(paneID); memcpy(keys + 32, &ps, 16);
        uint8_t *vals = alloc(*(void **)oldVals, 32 + stride, 7);
        *(uint64_t *)(vals + 16) = 1; *(uint64_t *)(vals + 24) = 2;
        uint8_t *pane = vals + 32;
        ((void *(*)(void *, void *, const void *))DPVWT(paneMeta, 2))(pane, oldVals + 32, paneMeta);  // initializeWithCopy
        DPSwiftStr ps2 = DPSwiftString(paneID); memcpy(pane, &ps2, 16);
        if (req[@"url"]) {
            DPURLValue u = { 0 };
            if (!DPSwiftURL([NSURL URLWithString:req[@"url"]], &u) || !u.obj || !u.wt) { free(model); return reply(nil, @"bad url"); }
            memcpy(pane + 16, &u, 16);                  // variant .webContent(TabWebContentModel): url
            memset(pane + 32, 0, 16);                   // title: nil
        }
        memset(pane + 104, 0, 8); pane[112] = 1;        // tabSessionID: nil
        DPSwiftStr ts = DPSwiftString(tabID); memcpy(model, &ts, 16);
        *(void **)(model + 48) = keys; *(void **)(model + 56) = vals;
        // InsertionLocation: parent .container(.window(spaceID, windowID)) at 0, position .fromStart(0) at 40.
        uint8_t loc[64] = { 0 };
        DPSwiftStr s1 = DPSwiftString(spaceID), s2 = DPSwiftString(windowID);
        memcpy(loc, &s1, 16); memcpy(loc + 16, &s2, 16); loc[32] = 0;
        *(int64_t *)(loc + 40) = [req[@"index"] longValue]; loc[48] = 0;
        Ivar sv = class_getInstanceVariable(object_getClass(ctl), "tabStoreUtilities");
        uint8_t *st = (uint8_t *)(__bridge void *)ctl + ivar_getOffset(sv);
        typedef void (*CreateFn)(void *, void *, __attribute__((swift_context)) void *) __attribute__((swiftcall));
        ((CreateFn)DPFnAt(st, @"S._createTab"))(model, loc, DPCtxAt(st, @"S._createTab"));
        return reply(@{ @"tab": tabID, @"pane": paneID, @"space": req[@"space"], @"spaceID": spaceID, @"window": windowID }, nil);
    }
    // Test-lab: a new tab through the window's WindowTabUtilities._createTab, with selection
    // .loadInBackground and a location in a space ("space" name, "ctl" controller index, "url", "index").
    if ([cmd isEqualToString:@"bgtab"]) {
        NSString *ferr = nil;
        if (!DPFeature(@"bgtab", &ferr)) return reply(nil, ferr);
        id sw = DPScriptWindowFor(req), prof = nil;
        for (id q in [sw valueForKey:@"appleScriptProfiles"]) if ([[q valueForKey:@"name"] isEqual:req[@"space"]]) prof = q;
        Ivar spv = prof ? class_getInstanceVariable(object_getClass(prof), "spaceID") : NULL;
        uint8_t *pb = (uint8_t *)(__bridge void *)prof;
        NSString *spaceID = spv ? DPLabSwiftStr(DPLabWord(pb + ivar_getOffset(spv)), DPLabWord(pb + ivar_getOffset(spv) + 8)) : nil, *windowID = [sw valueForKey:@"windowId"];
        if (!spaceID || !windowID) return reply(nil, @"no such space");
        NSString *uerr = nil; uint8_t *utils = DPLabWindowTabUtils(DPSpaceCtl(req), &uerr);
        if (!utils) return reply(nil, uerr);

        if (req[@"info"] && DPIsLab()) {  // the static address of closure fields of WindowTabUtilities, by offset, and their contexts
            NSMutableArray *out = [NSMutableArray array];
            for (NSNumber *o in req[@"info"]) {
                void *f = (void *)DPLabWord(utils + o.intValue), *c = (void *)DPLabWord(utils + o.intValue + 8); Dl_info di = { 0 };
                dladdr(f, &di);
                [out addObject:[NSString stringWithFormat:@"%@ 0x%lx %s ctx=%@", o, (uintptr_t)f - (uintptr_t)di.dli_fbase + 0x100000000UL, di.dli_fname ? strrchr(di.dli_fname, '/') + 1 : "-", DPLabHeapObject(c) ? NSStringFromClass(object_getClass(DPLabHeapObject(c))) : [NSString stringWithFormat:@"%p", c]]];
            }
            free(utils); return reply(out, nil);
        }
        // TabCreationOptions: every Optional field nil, then the fields this call sets.
        const void *optMeta = DPSwiftMetadata("18WindowTabUtilities18TabCreationOptionsV");
        const void *ccoMeta = DPSwiftMetadata("18WindowTabUtilities18TabCreationOptionsV22ContentCreationOptionsV");
        const void *urlpMeta = DPSwiftMetadata("18WindowTabUtilities18TabCreationOptionsV22ContentCreationOptionsV18InitializationTypeO27URLInitializationParametersV");
        const void *arrMeta = DPSwiftMetadata("s23_ContiguousArrayStorageCy18WindowTabUtilities18TabCreationOptionsV22ContentCreationOptionsVG");
        const void *initMeta = DPLayoutMeta(@"C.initializationType");
        if (!optMeta || !ccoMeta || !urlpMeta || !arrMeta || !initMeta || DPSwiftSize(optMeta) > 512) { free(utils); return reply(nil, @"missing type metadata"); }
        void (^nones)(uint8_t *, const void *, NSSet *) = ^(uint8_t *base, const void *meta, NSSet *skip) {
            NSDictionary *f = DPSwiftStructFields(meta);
            for (NSString *k in f) {
                if ([skip containsObject:k]) continue;
                const void *fm = DPFieldTypeMeta(meta, k);
                if (fm && *(uintptr_t *)fm == 0x202) DPStoreNone(base + [f[k][0] unsignedLongValue], ((const void **)fm)[2]);
            }
        };
        NSString *tabID = NSUUID.UUID.UUIDString, *paneID = NSUUID.UUID.UUIDString;
        DPURLValue u = { 0 };
        if (!DPSwiftURL([NSURL URLWithString:req[@"url"]], &u) || !u.obj) { free(utils); return reply(nil, @"bad url"); }
        size_t stride = *(size_t *)((uint8_t *)((void **)ccoMeta)[-1] + 0x48);
        void *(*alloc)(const void *, size_t, size_t) = dlsym(RTLD_DEFAULT, "swift_allocObject");
        uint8_t *arr = alloc(arrMeta, 32 + stride, 7);
        *(uint64_t *)(arr + 16) = 1; *(uint64_t *)(arr + 24) = 2;
        uint8_t *cco = arr + 32; memset(cco, 0, stride);
        nones(cco, ccoMeta, [NSSet setWithObjects:@"contentPaneID", nil]);
        DPSwiftStr ps = DPSwiftString(paneID); memcpy(cco + DPOff(@"C.contentPaneID"), &ps, 16);  // contentPaneID: some
        // initializationType .url: the first payload case, so tag 0, in the byte after the largest payload.
        uint8_t *up = cco + DPOff(@"C.initializationType");
        nones(up, urlpMeta, [NSSet set]);
        memcpy(up + DPOff(@"U.url"), &u, 16); up[DPOff(@"U.downloadStatus")] = 0; up[DPOff(@"U.forceAllowAutoplay")] = 0;
        up[DPSwiftSize(initMeta) - 1] = 0;
        cco[DPOff(@"C.startsMinimized")] = 0;
        uint8_t *opt = calloc(1, 512);
        nones(opt, optMeta, [NSSet setWithObjects:@"tabID", @"location", @"selectionOptions", nil]);
        DPSwiftStr ts = DPSwiftString(tabID); memcpy(opt + DPOff(@"O.tabID"), &ts, 16);
        *(void **)(opt + DPOff(@"O.contents")) = arr;
        opt[DPOff(@"O.selectionOptions")] = ([req[@"select"] boolValue] && DPIsLab()) ? 1 : 0;  // .loadInBackground (.select only in the lab: it shows the tab)
        // InsertionLocation (#O.location): parent .container(.window(space, window)) at 0 with its tag at 32,
        // position .fromStart(index) at 40 with its tag at 48.
        uint8_t *loc = opt + DPOff(@"O.location");
        DPSwiftStr s1 = DPSwiftString(spaceID), s2 = DPSwiftString(windowID);
        memcpy(loc, &s1, 16); memcpy(loc + 16, &s2, 16); loc[32] = 0;
        *(int64_t *)(loc + 40) = [req[@"index"] longValue]; loc[48] = 0;
        opt[DPOff(@"O.activateWindow")] = 0; opt[DPOff(@"O.skipSidebarUpsellDialog")] = 1; opt[DPOff(@"O.suppressBackgroundTabToast")] = 1;
        typedef void (*CreateFn)(void *, __attribute__((swift_context)) void *) __attribute__((swiftcall));
        ((CreateFn)DPFnAt(utils, @"W._createTab"))(opt, DPCtxAt(utils, @"W._createTab"));
        free(utils);
        return reply(@{ @"tab": tabID, @"pane": paneID, @"space": req[@"space"], @"spaceID": spaceID }, nil);
    }
    // A WindowTabUtilities closure of type (Identifier<TabModel>) -> (), by name: "_dismissTab", and in the lab
    // "_selectTab" and "_revealTabInCompactGroup". {"ctl", "fn", "tab"}. An older server sends "at" (the
    // Dia 1.63 offsets 256, 336, 672) instead of "fn".
    if ([cmd isEqualToString:@"wtutab"]) {
        NSString *fn = req[@"fn"] ?: @{ @256: @"_dismissTab", @336: @"_selectTab", @672: @"_revealTabInCompactGroup" }[req[@"at"] ?: @0], *ferr = nil;
        BOOL dismiss = [fn isEqual:@"_dismissTab"];
        if (!dismiss && !(DPIsLab() && ([fn isEqual:@"_selectTab"] || [fn isEqual:@"_revealTabInCompactGroup"]))) return reply(nil, @"function not allowed");  // _selectTab switches the space: lab only
        if (!DPFeature(dismiss ? @"dismisstab" : @"lab.selecttab", &ferr)) return reply(nil, ferr);
        NSString *key = [@"W." stringByAppendingString:fn];
        NSString *uerr = nil; uint8_t *utils = DPLabWindowTabUtils(DPSpaceCtl(req), &uerr);
        if (!utils) return reply(nil, uerr);
        DPSwiftStr t = DPSwiftString(req[@"tab"]);
        typedef void (*Fn)(uint64_t, uint64_t, __attribute__((swift_context)) void *) __attribute__((swiftcall));
        ((Fn)DPFnAt(utils, key))(t.a, t.b, DPCtxAt(utils, key));
        free(utils);
        return reply(@{ @"called": fn }, nil);
    }
    // Test-lab: WindowTabUtilities._closeUncontainedTabContents(tabs, nil): closes tabs that no container holds.
    // Identifier<TabModel> has the layout of String, so the set uses _ContiguousArrayStorage<String>. {"ctl", "tabs"}
    if ([cmd isEqualToString:@"closeuncontained"]) {
        if (!DPIsLab()) return reply(nil, @"closeuncontained works only in the lab Dia");
        NSString *ferr = nil;
        if (!DPFeature(@"lab.closeuncontained", &ferr)) return reply(nil, ferr);
        NSArray *tabs = req[@"tabs"];
        const void *arrMeta = DPSwiftMetadata("s23_ContiguousArrayStorageCySSG");
        if (!tabs.count || tabs.count > 15 || !arrMeta) return reply(nil, @"give 1 to 15 tabs");
        NSString *uerr = nil; uint8_t *utils = DPLabWindowTabUtils(DPSpaceCtl(req), &uerr);
        if (!utils) return reply(nil, uerr);
        void *(*alloc)(const void *, size_t, size_t) = dlsym(RTLD_DEFAULT, "swift_allocObject");
        uint8_t *arr = alloc(arrMeta, 32 + 16 * tabs.count, 7);
        *(uint64_t *)(arr + 16) = tabs.count; *(uint64_t *)(arr + 24) = 2 * tabs.count;
        for (NSUInteger i = 0; i < tabs.count; i++) { DPSwiftStr ts = DPSwiftString(tabs[i]); memcpy(arr + 32 + 16 * i, &ts, 16); }
        typedef void (*Fn)(void *, void *, void *, void *, __attribute__((swift_context)) void *) __attribute__((swiftcall));
        ((Fn)DPFnAt(utils, @"W._closeUncontainedTabContents"))(NULL, arr, NULL, NULL, DPCtxAt(utils, @"W._closeUncontainedTabContents"));
        free(utils);
        return reply(@{ @"closed": tabs }, nil);
    }
    // Test-lab: WindowTabUtilities._closeContentPanes(panes, behavior, false, false, reason, source, nil).
    // {"ctl", "panes": [ids], "behavior": 0 preserve .. 4, "source": 4 programmatic}
    if ([cmd isEqualToString:@"closepanes"]) {
        NSString *ferr = nil;
        if (!DPFeature(@"closepanes", &ferr)) return reply(nil, ferr);
        NSArray *panes = req[@"panes"];
        const void *arrMeta = DPSwiftMetadata("s23_ContiguousArrayStorageCy17ContentPaneModels13ContentPaneIDVG");
        if (!panes.count || panes.count > 15 || !arrMeta) return reply(nil, @"give 1 to 15 panes");
        NSString *uerr = nil; uint8_t *utils = DPLabWindowTabUtils(DPSpaceCtl(req), &uerr);
        if (!utils) return reply(nil, uerr);
        void *(*alloc)(const void *, size_t, size_t) = dlsym(RTLD_DEFAULT, "swift_allocObject");
        uint8_t *arr = alloc(arrMeta, 32 + 16 * panes.count, 7);
        *(uint64_t *)(arr + 16) = panes.count; *(uint64_t *)(arr + 24) = 2 * panes.count;
        for (NSUInteger i = 0; i < panes.count; i++) { DPSwiftStr ps = DPSwiftString(panes[i]); memcpy(arr + 32 + 16 * i, &ps, 16); }
        DPSwiftStr reason = DPSwiftString(req[@"reason"] ?: @"lab");
        typedef void (*CloseFn)(void *, void *, uint8_t, uint8_t, uint8_t, uint64_t, uint64_t, uint8_t, void *, void *, __attribute__((swift_context)) void *) __attribute__((swiftcall));
        // OrderedSet: hash storage nil (small set), then the elements array.
        ((CloseFn)DPFnAt(utils, @"W._closeContentPanes"))(NULL, arr, [req[@"behavior"] unsignedCharValue], 0, 0, reason.a, reason.b, req[@"source"] ? [req[@"source"] unsignedCharValue] : 4, NULL, NULL, DPCtxAt(utils, @"W._closeContentPanes"));
        free(utils);
        return reply(@{ @"closed": panes }, nil);
    }
    // Test-lab: TabStoreUtilities._processPendingMutationsSynchronously on controller "ctl": writes pending tab changes now.
    if ([cmd isEqualToString:@"flushtabs"]) {
        NSString *ferr = nil;
        if (!DPFeature(@"flushtabs", &ferr)) return reply(nil, ferr);
        id ctl = DPSpaceCtl(req);
        Ivar sv = ctl ? class_getInstanceVariable(object_getClass(ctl), "tabStoreUtilities") : NULL;
        if (!sv) return reply(nil, @"no controller");
        uint8_t *st = (uint8_t *)(__bridge void *)ctl + ivar_getOffset(sv);
        ((DPFnVoid)DPFnAt(st, @"S._processPendingMutationsSynchronously"))(DPCtxAt(st, @"S._processPendingMutationsSynchronously"));
        return reply(@{ @"flushed": @YES }, nil);
    }
    // Test-lab: TabQueryUtilities._softDeletedWindowIDs, and for "window" the item count of
    // _windowItemIDsAcrossSpaces. With "restore": TabStoreUtilities._restoreWindow.
    if ([cmd isEqualToString:@"storewindows"]) {
        if (!DPIsLab()) return reply(nil, @"storewindows works only in the lab Dia");
        NSString *ferr = nil;
        if (!DPFeature(@"lab.storewindows", &ferr)) return reply(nil, ferr);
        id ctl = DPSpaceCtl(req);
        Ivar qv = ctl ? class_getInstanceVariable(object_getClass(ctl), "tabQueryUtilities") : NULL;
        Ivar sv = ctl ? class_getInstanceVariable(object_getClass(ctl), "tabStoreUtilities") : NULL;
        if (!qv || !sv) return reply(nil, @"no controller");
        uint8_t *q = (uint8_t *)(__bridge void *)ctl + ivar_getOffset(qv), *st = (uint8_t *)(__bridge void *)ctl + ivar_getOffset(sv);
        NSMutableDictionary *out = [NSMutableDictionary dictionary];
        uint8_t *arr = ((DPFnVoid)DPFnAt(q, @"Q._softDeletedWindowIDs"))(DPCtxAt(q, @"Q._softDeletedWindowIDs"));
        long n = arr ? (long)DPLabWord(arr + 16) : 0; NSMutableArray *ids = [NSMutableArray array];
        for (long i = 0; i < n && i < 50; i++) [ids addObject:DPLabSwiftStr(DPLabWord(arr + 32 + 16 * i), DPLabWord(arr + 40 + 16 * i)) ?: @"?"];
        out[@"softDeletedWindows"] = ids;
        if (req[@"window"]) {
            DPSwiftStr w = DPSwiftString(req[@"window"]);
            // OrderedSet<TabItem.ID> comes back in two registers: hash storage, elements array. The count is enough.
            typedef struct { void *storage, *elements; } DPOSet;
            typedef DPOSet (*SetFn2)(uint64_t, uint64_t, __attribute__((swift_context)) void *) __attribute__((swiftcall));
            DPOSet os = ((SetFn2)DPFnAt(q, @"Q._windowItemIDsAcrossSpaces"))(w.a, w.b, DPCtxAt(q, @"Q._windowItemIDsAcrossSpaces"));
            long ni = os.elements ? (long)DPLabWord((uint8_t *)os.elements + 16) : -1;
            out[@"windowItems"] = @(ni);
            NSMutableArray *items = [NSMutableArray array];  // TabItem.ID: String, then the case byte (0 tab, 1 group); stride 24
            for (long i = 0; i < ni && i < 50; i++) { uint8_t *e = (uint8_t *)os.elements + 32 + 24 * i, tg = 9; DPLabRead(e + 16, &tg, 1); [items addObject:[NSString stringWithFormat:@"%@ %@", tg == 0 ? @"tab" : @"group", DPLabSwiftStr(DPLabWord(e), DPLabWord(e + 8)) ?: @"?"]]; }
            out[@"items"] = items;
            if ([req[@"restore"] boolValue]) {
                DPSwiftStr w2 = DPSwiftString(req[@"window"]);
                typedef BOOL (*RFn)(uint64_t, uint64_t, __attribute__((swift_context)) void *) __attribute__((swiftcall));
                out[@"restored"] = @(((RFn)DPFnAt(st, @"S._restoreWindow"))(w2.a, w2.b, DPCtxAt(st, @"S._restoreWindow")));
            }
        }
        return reply(out, nil);
    }
    // Test-lab: TabStoreUtilities._moveItems: moves tabs into .container(.window(space, window)) at
    // .fromEnd(0), style .includingLeadingMovedItem. {"ctl", "tabs": [ids], "space": name}
    if ([cmd isEqualToString:@"moveitems"]) {
        if (!DPIsLab()) return reply(nil, @"moveitems works only in the lab Dia");
        NSString *ferr = nil;
        if (!DPFeature(@"lab.moveitems", &ferr)) return reply(nil, ferr);
        NSArray *tabs = req[@"tabs"];
        const void *arrMeta = DPSwiftMetadata("s23_ContiguousArrayStorageCy9TabModels7TabItemO2IDOG");
        if (!tabs.count || tabs.count > 15 || !arrMeta) return reply(nil, @"give 1 to 15 tabs");
        id sw = DPScriptWindowFor(req), prof = nil;
        for (id qq in [sw valueForKey:@"appleScriptProfiles"]) if ([[qq valueForKey:@"name"] isEqual:req[@"space"]]) prof = qq;
        Ivar spv = prof ? class_getInstanceVariable(object_getClass(prof), "spaceID") : NULL;
        uint8_t *pb = (uint8_t *)(__bridge void *)prof;
        NSString *spaceID = spv ? DPLabSwiftStr(DPLabWord(pb + ivar_getOffset(spv)), DPLabWord(pb + ivar_getOffset(spv) + 8)) : nil, *windowID = [sw valueForKey:@"windowId"];
        if (!spaceID || !windowID) return reply(nil, @"no such space");
        id ctl = DPSpaceCtl(req);
        Ivar sv = ctl ? class_getInstanceVariable(object_getClass(ctl), "tabStoreUtilities") : NULL;
        if (!sv) return reply(nil, @"no controller");
        uint8_t *st = (uint8_t *)(__bridge void *)ctl + ivar_getOffset(sv);
        void *(*alloc)(const void *, size_t, size_t) = dlsym(RTLD_DEFAULT, "swift_allocObject");
        uint8_t *arr = alloc(arrMeta, 32 + 24 * tabs.count, 7);
        *(uint64_t *)(arr + 16) = tabs.count; *(uint64_t *)(arr + 24) = 2 * tabs.count;
        for (NSUInteger i = 0; i < tabs.count; i++) { uint8_t *e = arr + 32 + 24 * i; memset(e, 0, 24); DPSwiftStr ts = DPSwiftString(tabs[i]); memcpy(e, &ts, 16); e[16] = 0; }
        uint8_t loc[64] = { 0 };
        DPSwiftStr s1 = DPSwiftString(spaceID), s2 = DPSwiftString(windowID);
        memcpy(loc, &s1, 16); memcpy(loc + 16, &s2, 16); loc[32] = 0;
        *(int64_t *)(loc + 40) = 0; loc[48] = 1;                              // .fromEnd(0)
        typedef BOOL (*MoveFn)(void *, void *, void *, uint8_t, __attribute__((swift_context)) void *) __attribute__((swiftcall));
        BOOL ok = ((MoveFn)DPFnAt(st, @"S._moveItems"))(NULL, arr, loc, 0, DPCtxAt(st, @"S._moveItems"));
        return reply(@{ @"moved": @(ok), @"window": windowID, @"spaceID": spaceID }, nil);
    }
    // The content panes of a tab from TabQueryUtilities._tab: id and tabSessionID. It reads
    // only typed fields, never probes words as objects. {"ctl", "tab"}
    // The Dia tab id and content pane id for a Chromium tab id: {"chromeTabId"}. Read-only; works outside the lab.
    // Take over: the user clicked "Take over" in the toolbar list, so the user's window shows the tab.
    // Dia's scripting focus selects the tab by Dia id and shows its space. Only that click calls this.
    if ([cmd isEqualToString:@"showtab"]) {
        id sw = nil, p = nil, t = nil;
        if (!DPFindScriptTab(req[@"tab"], &sw, &p, &t)) return reply(nil, @"no such tab in the user's window");
        DPFocusScript(t);
        // A switch of space takes Dia a moment: check every 0.2 s, for at most 2 s.
        DPWhenShown([sw valueForKey:@"windowId"], req[@"tab"], 10, ^(BOOL shown, NSString *space) {
            reply(@{ @"space": space, @"shown": @(shown) }, nil);
        });
        return;
    }
    if ([cmd isEqualToString:@"diatab"]) {
        if (![req[@"chromeTabId"] isKindOfClass:NSNumber.class]) return reply(nil, @"chromeTabId is required");
        NSString *err = nil;
        NSDictionary *r = DPDiaTabForSession([req[@"chromeTabId"] unsignedLongLongValue], &err);
        return reply(r, r ? nil : err);
    }
    if ([cmd isEqualToString:@"tabpanes"]) {
        NSString *ferr = nil;
        if (!DPFeature(@"findtab", &ferr)) return reply(nil, ferr);
        id ctl = DPSpaceCtl(req);
        Ivar qv = ctl ? class_getInstanceVariable(object_getClass(ctl), "tabQueryUtilities") : NULL;
        if (!qv || !req[@"tab"]) return reply(nil, @"no controller or tab");
        uint8_t *q = (uint8_t *)(__bridge void *)ctl + ivar_getOffset(qv);
        uint8_t model[1024] = { 0 };
        if (DPSwiftSize(DPOwnerMeta(@"T")) > sizeof model || !DPQueryTab(q, req[@"tab"], model)) return reply(nil, @"no such tab in that controller");
        const void *paneMeta = DPOwnerMeta(@"P");
        size_t stride = *(size_t *)((uint8_t *)((void **)paneMeta)[-1] + 0x48);
        long n = 0; uint8_t *panes = DPTabPanes(model, &n);
        NSMutableArray *out = [NSMutableArray array];
        for (long i = 0; i < n && i < 8; i++) {
            uint8_t *pn = panes + stride * i; uint64_t sid = 0;
            [out addObject:@{ @"pane": DPPaneID(pn) ?: @"?", @"tabSessionID": DPPaneSession(pn, &sid) ? @(sid) : [NSNull null] }];
        }
        DPDestroyTab(model);
        return reply(@{ @"tab": req[@"tab"], @"panes": out }, nil);
    }
    // Test-lab: TabStoreUtilities._moveContent(pane, tab, position) on controller "ctl". Moves a content pane
    // into a tab. {"pane", "tab", "index", "end": true for .fromEnd}
    if ([cmd isEqualToString:@"movecontent"]) {
        NSString *ferr = nil;
        if (!DPFeature(@"movecontent", &ferr)) return reply(nil, ferr);
        id ctl = DPSpaceCtl(req);
        Ivar sv = ctl ? class_getInstanceVariable(object_getClass(ctl), "tabStoreUtilities") : NULL;
        if (!sv || !req[@"pane"] || !req[@"tab"]) return reply(nil, @"no controller, pane or tab");
        uint8_t *st = (uint8_t *)(__bridge void *)ctl + ivar_getOffset(sv);
        DPSwiftStr p = DPSwiftString(req[@"pane"]), t = DPSwiftString(req[@"tab"]);
        typedef BOOL (*MoveFn)(uint64_t, uint64_t, uint64_t, uint64_t, int64_t, uint8_t, __attribute__((swift_context)) void *) __attribute__((swiftcall));
        BOOL ok = ((MoveFn)DPFnAt(st, @"S._moveContent"))(p.a, p.b, t.a, t.b, [req[@"index"] longValue], [req[@"end"] boolValue] ? 1 : 0, DPCtxAt(st, @"S._moveContent"));
        NSMutableDictionary *out = [@{ @"moved": @(ok) } mutableCopy];
        if (req[@"closeTab"]) {  // then, in the same main-queue turn, close the emptied tab through WindowTabUtilities._closeTabs
            Ivar qv = class_getInstanceVariable(object_getClass(ctl), "tabQueryUtilities");
            uint8_t *q = (uint8_t *)(__bridge void *)ctl + ivar_getOffset(qv);
            uint8_t model[1024] = { 0 };
            BOOL still = DPSwiftSize(DPOwnerMeta(@"T")) <= sizeof model && DPQueryTab(q, req[@"closeTab"], model);
            if (still) DPDestroyTab(model);
            out[@"closeTabStillInStore"] = @(still);
            NSString *uerr = nil; uint8_t *utils = DPLabWindowTabUtils(DPSpaceCtl(req), &uerr);
            const void *arrMeta = DPSwiftMetadata("s23_ContiguousArrayStorageCySSG");
            if (!utils || !arrMeta) return reply(nil, uerr ?: @"no array type");
            void *(*alloc)(const void *, size_t, size_t) = dlsym(RTLD_DEFAULT, "swift_allocObject");
            uint8_t *arr = alloc(arrMeta, 48, 7);
            *(uint64_t *)(arr + 16) = 1; *(uint64_t *)(arr + 24) = 2;
            DPSwiftStr ct2 = DPSwiftString(req[@"closeTab"]); memcpy(arr + 32, &ct2, 16);
            DPSwiftStr reason = DPSwiftString(@"lab");
            typedef void (*CloseTabsFn)(void *, void *, uint8_t, uint8_t, uint8_t, uint64_t, uint64_t, uint8_t, void *, void *, __attribute__((swift_context)) void *) __attribute__((swiftcall));
            // (tabs, behavior, false, false, reason, scope nil = 2, completion nil)
            ((CloseTabsFn)DPFnAt(utils, @"W._closeTabs"))(NULL, arr, req[@"behavior"] ? [req[@"behavior"] unsignedCharValue] : 2, 0, 0, reason.a, reason.b, 2, NULL, NULL, DPCtxAt(utils, @"W._closeTabs"));
            free(utils);
            out[@"closedTab"] = req[@"closeTab"];
        }
        return reply(out, nil);
    }
    // Test-lab diagnostic: the cases of an enum type, payload cases first, with payload types.
    // {"type": mangled name, "path": [field names from a struct type]}.
    if ([cmd isEqualToString:@"enuminfo"]) {
        if (!DPIsLab()) return reply(nil, @"enuminfo works only in the lab Dia");
        const void *m = DPSwiftMetadata([req[@"type"] UTF8String]);
        for (NSString *k in req[@"path"] ?: @[]) m = [k isEqual:@"?"] ? (m ? ((const void **)m)[2] : NULL) : DPFieldTypeMeta(m, k);
        if (!m) return reply(nil, @"no type");
        uintptr_t kind = *(uintptr_t *)m;
        if (kind != 0x201 && kind != 0x202) return reply(DPTypeInfo(m), nil);
        const uint8_t *desc = ((const uint8_t **)m)[1], *fd = DPRel(desc + 16);
        uint32_t npay = *(const uint32_t *)(desc + 20) & 0xFFFFFF, nempty = *(const uint32_t *)(desc + 24);
        const void *(*get)(const char *, size_t, const void *, const void *const *) = dlsym(RTLD_DEFAULT, "swift_getTypeByMangledNameInContext");
        NSMutableArray *cases = [NSMutableArray array];
        uint16_t recSize = fd ? *(const uint16_t *)(fd + 10) : 0; uint32_t nrec = fd ? *(const uint32_t *)(fd + 12) : 0;
        for (uint32_t i = 0; i < nrec; i++) {
            const uint8_t *rec = fd + 16 + i * recSize;
            const char *name = DPRel(rec + 8); const uint8_t *type = DPRel(rec + 4);
            const void *pm = type ? get((const char *)type, DPMangledLen(type), desc, (const void *const *)((const void **)m + 2)) : NULL;
            [cases addObject:[NSString stringWithFormat:@"%u %s%@", i, name ?: "?", pm ? [NSString stringWithFormat:@" (%@ size=%zu)", DPTypeName(pm), DPSwiftSize(pm)] : @""]];
        }
        return reply(@{ @"type": DPTypeName(m), @"size": @(DPSwiftSize(m)), @"payloadCases": @(npay), @"emptyCases": @(nempty), @"cases": cases }, nil);
    }
    // Test-lab diagnostic: String-typed ivars of an object (two words) and the String keys of
    // Dictionary ivars whose key type is a String wrapper. {"root", "tab", "path", "strings": [...], "dicts": [...]}
    if ([cmd isEqualToString:@"strfields"]) {
        if (!DPIsLab()) return reply(nil, @"strfields works only in the lab Dia");
        id obj = DPLabRoot(req[@"root"], req[@"tab"]);
        for (NSString *k in req[@"path"] ?: @[]) obj = DPLabStep(obj, k);
        if (!obj) return reply(nil, @"nil object");
        uint8_t *base = (uint8_t *)(__bridge void *)obj; NSMutableDictionary *out = [NSMutableDictionary dictionary];
        for (NSString *n in req[@"strings"] ?: @[]) { Ivar iv = class_getInstanceVariable(object_getClass(obj), n.UTF8String); if (iv) out[n] = DPLabSwiftStr(DPLabWord(base + ivar_getOffset(iv)), DPLabWord(base + ivar_getOffset(iv) + 8)) ?: @"?"; }
        for (NSString *n in req[@"dicts"] ?: @[]) {
            Ivar iv = class_getInstanceVariable(object_getClass(obj), n.UTF8String); if (!iv) continue;
            uint8_t *st = (uint8_t *)DPLabWord(base + ivar_getOffset(iv)); int8_t scale = 0; DPLabRead(st + 32, &scale, 1);
            uint8_t *keys = (uint8_t *)DPLabWord(st + 48); NSMutableArray *ks = [NSMutableArray array];
            for (long b = 0; keys && scale >= 0 && scale < 16 && b < (1L << scale); b++)
                if (DPLabWord(st + 64 + 8 * (b / 64)) & (1ULL << (b % 64))) [ks addObject:DPLabSwiftStr(DPLabWord(keys + 16 * b), DPLabWord(keys + 16 * b + 8)) ?: @"?"];
            out[n] = ks;
        }
        return reply(out, nil);
    }
    if ([cmd isEqualToString:@"trace_start"]) { DPTraceInstall(); DPTraceLog = [NSMutableArray array]; return reply(@{ @"tracing": @YES }, nil); }
    if ([cmd isEqualToString:@"trace_read"]) { NSArray *log = DPTraceLog ?: @[]; if ([req[@"stop"] boolValue]) DPTraceLog = nil; return reply(log, nil); }
    // Shows a tab in the agent window, by Dia tab id. Hooks stop any raise.
    if ([cmd isEqualToString:@"agentselect"]) {
        NSWindow *agent = DPAgentWindow();
        id target = nil;
        for (id sw in [NSApp valueForKey:@"appleScriptWindows"]) {
            if (![agent.identifier isEqual:[sw valueForKey:@"windowId"]]) continue;
            for (id p in [sw valueForKey:@"appleScriptProfiles"]) for (id t in [p valueForKey:@"appleScriptTabs"]) if ([[t valueForKey:@"tabId"] isEqual:req[@"tab"]]) target = t;
        }
        if (!target) return reply(nil, @"no such tab in the agent window");
        DPAgentAction = YES;
        DPFocusScript(target);
        DPAfter(0.8, ^{ DPAgentAction = NO; if (agent.alphaValue != 0) DPHide(agent); reply(@{ @"selected": @YES }, nil); });
        return;
    }
    // The Chromium window id of the space a user window shows now.
    if ([cmd isEqualToString:@"shownwindow"]) {
        NSWindow *w = DPWindowWithID(req[@"window"]);
        id browser = w ? DPBrowserOfWindow(w) : nil;
        id sidObj = [browser respondsToSelector:@selector(sessionId)] ? [browser valueForKey:@"sessionId"] : nil;
        id sid = [sidObj respondsToSelector:@selector(identifier)] ? [sidObj valueForKey:@"identifier"] : nil;
        return sid ? reply(@{ @"chromeWindowId": sid }, nil) : reply(nil, @"no Chromium window for that window");
    }
    // Every tab of every space in the user's window, from Dia's scripting model, by Dia tab id.
    // Titles only when asked, because they are the user's private data.
    if ([cmd isEqualToString:@"spacetabs"]) {
        NSWindow *agent = [req[@"all"] boolValue] ? nil : DPAgentWindow();
        BOOL titles = [req[@"titles"] boolValue];
        NSMutableArray *out = [NSMutableArray array];
        for (id sw in [NSApp valueForKey:@"appleScriptWindows"]) {
            NSString *wid = [sw valueForKey:@"windowId"];
            if (agent && [agent.identifier isEqual:wid]) continue;
            NSString *shown = [[sw valueForKey:@"activeProfile"] valueForKey:@"name"];
            for (id p in [sw valueForKey:@"appleScriptProfiles"]) {
                NSString *name = [p valueForKey:@"name"];
                if (req[@"space"] && ![req[@"space"] isEqual:name]) continue;
                NSMutableArray *tabs = [NSMutableArray array];
                for (id t in [p valueForKey:@"appleScriptTabs"]) {
                    NSMutableDictionary *d = [@{ @"id": [t valueForKey:@"tabId"] ?: @"", @"url": [t valueForKey:@"URL"] ?: @"",
                                                 @"pinned": [t valueForKey:@"isPinned"] ?: @NO, @"favorite": [t valueForKey:@"isFavorite"] ?: @NO,
                                                 @"focused": [t valueForKey:@"isFocused"] ?: @NO } mutableCopy];
                    if (titles) d[@"title"] = [t valueForKey:@"title"] ?: @"";
                    [tabs addObject:d];
                }
                [out addObject:@{ @"window": wid ?: @"", @"space": name ?: @"", @"spaceID": DPSwiftValue(p, @"spaceID") ?: @"",
                                  @"shown": @([name isEqual:shown]), @"windowNumber": @(DPWindowWithID(wid).windowNumber), @"tabs": tabs }];
            }
        }
        return reply(out, nil);
    }
    // Shows a space in the agent window only, and returns the Chromium window id of that space's
    // browser there, so the extension can open tabs in it. The user's window keeps its space.
    if ([cmd isEqualToString:@"agentspace"]) {
        NSString *want = req[@"space"];
        return DPEnsureAgentWindow(^(NSWindow *w, NSString *err) {
            if (!w) return reply(nil, err);
            id sw = nil;
            for (id x in [NSApp valueForKey:@"appleScriptWindows"]) if ([[x valueForKey:@"windowId"] isEqual:w.identifier]) sw = x;
            id profile = nil;
            for (id p in [sw valueForKey:@"appleScriptProfiles"]) if ([[p valueForKey:@"name"] isEqual:want]) profile = p;
            if (!profile) return reply(nil, [NSString stringWithFormat:@"no space named %@", want]);
            void (^finish)(void) = ^{
                id fresh = nil;
                for (id x in [NSApp valueForKey:@"appleScriptWindows"]) if ([[x valueForKey:@"windowId"] isEqual:w.identifier]) fresh = x;
                id browser = DPBrowserOfWindow(w);
                // ArcSessionID wraps Chromium's SessionID, which is the extension's window id.
                id sidObj = [browser respondsToSelector:@selector(sessionId)] ? [browser valueForKey:@"sessionId"] : nil;
                id sid = [sidObj respondsToSelector:@selector(identifier)] ? [sidObj valueForKey:@"identifier"] : nil;
                reply(@{ @"space": [[fresh valueForKey:@"activeProfile"] valueForKey:@"name"] ?: @"", @"chromeWindowId": sid ?: NSNull.null, @"hidden": @(w.alphaValue == 0) }, nil);
            };
            if ([[[sw valueForKey:@"activeProfile"] valueForKey:@"name"] isEqual:want]) return finish();
            DPAgentAction = YES;
            @try { ((void (*)(id, SEL, id))objc_msgSend)(profile, @selector(focus:), nil); } @catch (NSException *e) {}
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                DPAgentAction = NO;
                DPHide(w);
                finish();
            });
        });
    }
    // Rows in the agent window: Dia tab id and depth, no titles.
    if ([cmd isEqualToString:@"agentrows"]) {
        NSWindow *w = DPAgentWindow();
        if (!w) return reply(nil, @"no agent window");
        NSMutableArray *out = [NSMutableArray array];
        for (NSView *row in DPRowsInWindow(w)) [out addObject:@{ @"id": DPRowTabID(row) ?: @"", @"depth": @(DPGroupDepth(row)) }];
        return reply(out, nil);
    }
    if ([cmd isEqualToString:@"agentwindow_close"]) {
        NSWindow *w = DPAgentWindow();
        // After a relaunch Dia restores the agent window as a plain visible window, so the
        // caller can name it by its identifier. It must not be the only Dia window.
        if (req[@"identifier"]) {
            w = nil;
            NSInteger dia = 0;
            for (NSWindow *x in NSApp.windows) {
                if ([x.identifier isEqual:req[@"identifier"]]) w = x;
                if (x.isVisible && [x.identifier length] == 36) dia++;
            }
            if (w && dia < 2) return reply(nil, @"refused: that is the only Dia window");
        }
        if (!w) return reply(@{ @"closed": @NO }, nil);
        w.alphaValue = 0;
        objc_setAssociatedObject(NSApp, DPAgentWindowKey, nil, OBJC_ASSOCIATION_RETAIN);
        DPSaveAgentID(nil);
        [w performClose:nil];
        if (w.isVisible) [w close];
        return reply(@{ @"closed": @YES }, nil);
    }
    // Diagnostic: the items of one main-menu menu, with their action and target class.
    if ([cmd isEqualToString:@"mainmenu"]) {
        NSMenu *menu = [NSApp.mainMenu itemWithTitle:req[@"menu"] ?: @"File"].submenu;
        if ([menu.delegate respondsToSelector:@selector(menuNeedsUpdate:)]) [menu.delegate menuNeedsUpdate:menu];
        [menu update];
        NSMutableArray *out = [NSMutableArray array];
        for (NSMenuItem *i in menu.itemArray) if (!i.isSeparatorItem)
            [out addObject:[NSString stringWithFormat:@"%@ -> %@ %@ enabled=%d", i.title, i.target ? NSStringFromClass([i.target class]) : @"(responder chain)", NSStringFromSelector(i.action), i.enabled]];
        return reply(out, nil);
    }
    // Diagnostic: every class whose own instance methods include a selector that contains `match`.
    if ([cmd isEqualToString:@"findsel"]) {
        NSString *match = req[@"match"] ?: @"";
        unsigned n = 0;
        Class *all = objc_copyClassList(&n);
        NSMutableArray *out = [NSMutableArray array];
        for (unsigned i = 0; i < n && out.count < 40; i++) {
            unsigned k = 0;
            Method *ms = class_copyMethodList(all[i], &k);
            for (unsigned j = 0; j < k; j++) {
                NSString *sel = NSStringFromSelector(method_getName(ms[j]));
                if ([sel containsString:match]) [out addObject:[NSString stringWithFormat:@"%s -%@", class_getName(all[i]), sel]];
            }
            free(ms);
        }
        free(all);
        return reply(out, nil);
    }
    // Diagnostic: every loaded class with an ivar whose name contains `match`.
    if ([cmd isEqualToString:@"findivar"]) {
        NSString *match = req[@"match"] ?: @"";
        unsigned n = 0;
        Class *all = objc_copyClassList(&n);
        NSMutableArray *out = [NSMutableArray array];
        for (unsigned i = 0; i < n && out.count < 40; i++) {
            unsigned k = 0;
            Ivar *vs = class_copyIvarList(all[i], &k);
            for (unsigned j = 0; j < k; j++) {
                const char *name = ivar_getName(vs[j]);
                if (name && strstr(name, match.UTF8String)) [out addObject:[NSString stringWithFormat:@"%s . %s", class_getName(all[i]), name]];
            }
            free(vs);
        }
        free(all);
        return reply(out, nil);
    }
    // Diagnostic: the field names in one tab row's model state (values dropped).
    if ([cmd isEqualToString:@"statefields"]) {
        NSView *row = DPAllTabRows().firstObject;
        id st = DPTabState(row);
        NSString *d = [st description] ?: @"";
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"([A-Za-z_][A-Za-z0-9_]*):" options:0 error:nil];
        NSMutableOrderedSet *names = [NSMutableOrderedSet orderedSet];
        for (NSTextCheckingResult *m in [re matchesInString:d options:0 range:NSMakeRange(0, d.length)]) [names addObject:[d substringWithRange:[m rangeAtIndex:1]]];
        return reply(@{ @"stateClass": st ? NSStringFromClass([st class]) : @"nil", @"fields": names.array }, nil);
    }
    // Closes any open popover, such as an icon picker, without choosing anything.
    if ([cmd isEqualToString:@"closepopover"]) {
        NSWindow *picker = DPVisiblePopover();
        if (!picker) return reply(@{ @"closed": @NO }, nil);
        id pop = DPAXFind(picker, ^BOOL(id el) { return [DPAXRole(el) isEqualToString:NSAccessibilityPopoverRole]; });
        if (!(pop && [pop respondsToSelector:@selector(accessibilityPerformCancel)] && [pop accessibilityPerformCancel])) [picker orderOut:nil];
        return reply(@{ @"closed": @YES }, nil);
    }
    // Diagnostic: Dia's windows, class and size only.
    if ([cmd isEqualToString:@"windows"]) {
        NSMutableArray *out = [NSMutableArray array];
        for (NSWindow *w in NSApp.windows)
            [out addObject:[NSString stringWithFormat:@"%@ visible=%d alpha=%.1f %@", NSStringFromClass(w.class), w.isVisible, w.alphaValue, NSStringFromSize(w.frame.size)]];
        return reply(out, nil);
    }
    // Diagnostic: a tab's menu both ways, top-level titles only.
    if ([cmd isEqualToString:@"tabmenus"]) {
        NSView *row = DPTabRow(tab);
        if (!row) return reply(nil, @"no row");
        NSMutableArray *b = [NSMutableArray array];
        NSMenu *m = DPMenuOfView(row);
        for (NSMenuItem *i in m.itemArray) if (!i.isSeparatorItem && !i.submenu)
            [b addObject:[NSString stringWithFormat:@"%@ -> %@ %@", i.title, i.target ? NSStringFromClass([i.target class]) : @"nil", NSStringFromSelector(i.action)]];
        return reply(@{ @"delegate": m.delegate ? NSStringFromClass([m.delegate class]) : @"nil", @"menuClass": NSStringFromClass(m.class), @"items": b }, nil);
    }
    if ([cmd isEqualToString:@"focus"]) {
        NSWindow *w = DPSidebarWindow(tab);
        NSResponder *r = w.firstResponder;
        return reply(@{ @"active": @(NSApp.isActive), @"window": w.title ?: @"", @"firstResponder": r ? NSStringFromClass(r.class) : @"" }, nil);
    }
    if (!tab && ![cmd isEqualToString:@"statefields"]) return reply(nil, @"tab is required");
    if ([cmd isEqualToString:@"nest"]) return DPNest(tab, reply);
    if ([cmd isEqualToString:@"iconnames"]) return DPIconNames(tab, reply);
    if ([cmd isEqualToString:@"icon"]) return DPIcon(tab, [req[@"icon"] isKindOfClass:NSString.class] ? req[@"icon"] : @"circlesInHexagon", [req[@"clear"] boolValue], reply);
    if ([cmd isEqualToString:@"items"] || [cmd isEqualToString:@"run"]) {
        NSString *error = nil;
        NSString *kind = req[@"kind"] ?: @"tab";
        if ([cmd isEqualToString:@"items"]) {
            NSMenu *menu = DPMenuFor(kind, tab, &error);
            if (!menu) return reply(nil, error);
            NSMutableArray *out = [NSMutableArray array];
            DPListItems(menu, @"", out);
            return reply(out, nil);
        }
        NSMenuItem *item = DPItemFor(kind, tab, req[@"item"] ?: @"", &error);
        if (!item) return reply(nil, error);
        NSWindow *window = DPSidebarWindow(tab);
        NSResponder *before = window.firstResponder;
        NSString *ran = item.title;
        // While the item runs and Dia settles, Dia may not raise a window or activate itself.
        DPAgentAction = YES;
        DPRunItem(item);
        DPRestoreFocus(window, before);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            DPAgentAction = NO;
            NSWindow *agent = DPAgentWindow();
            if (agent && agent.alphaValue != 0) DPHide(agent);
            reply(@{ @"ran": ran }, nil);
        });
        return;
    }
    reply(nil, [NSString stringWithFormat:@"unknown cmd %@", cmd]);
}


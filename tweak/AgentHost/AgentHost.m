// AgentHost: a local DiaTweaks tweak that lets dia-bridge run Dia's own sidebar menu items
// (group icon, nested group, separate, color, move) without showing a menu. A shown menu brings
// Dia's window to the front; a menu item run from code does not.
//
// Protocol: one JSON object per line on the Unix socket
//   ~/Library/Application Support/dia-bridge/host.sock   (mode 0600, same-user peers only)
// Requests:  {"id":1,"cmd":"ping"}
//            {"id":2,"cmd":"rows"}
//            {"id":3,"cmd":"items","kind":"tab"|"group","tab":"<tab title>"}
//            {"id":4,"cmd":"run","kind":"tab"|"group","tab":"<tab title>","item":"Add Icon…|Change Icon…"}
//            {"id":5,"cmd":"focus"}
// Replies:   {"id":N,"ok":true,"res":...} or {"id":N,"ok":false,"err":"..."}
#import "StdPatch/StdPatch.h"
#import <objc/runtime.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <os/log.h>

extern DPPatch DPAgentHost;

static NSString *const DPHostVersion = @"0.2";

#pragma mark - Sidebar lookup

static NSString *DPRowTitle(NSView *tab) {
    NSString *title = tab.accessibilityTitle;
    return [title isKindOfClass:NSString.class] ? title : nil;
}

static void DPCollectTabs(NSView *root, Class kind, NSMutableArray<NSView *> *out) {
    if (!root || root.hidden) return;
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

static NSView *DPTabRow(NSString *title) {
    for (NSView *row in DPAllTabRows())
        if ([DPRowTitle(row) isEqualToString:title]) return row;
    return nil;
}

// The innermost group around a tab row, and that group's header view.
static NSView *DPGroupViewOf(NSView *row) {
    for (NSView *view = row.superview; view; view = view.superview)
        if (DPIsKind(view, DPDiaTabGroupView)) return view;
    return nil;
}

static NSView *DPFindHeader(NSView *root) {
    if (DPIsKind(root, DPDiaTabGroupHeader)) return root;
    for (NSView *sub in root.subviews) {
        if (DPIsKind(sub, DPDiaTabGroupView)) continue;  // a nested group's header is not ours
        NSView *found = DPFindHeader(sub);
        if (found) return found;
    }
    return nil;
}

static NSInteger DPGroupDepth(NSView *row) {
    NSInteger depth = 0;
    for (NSView *view = row.superview; view; view = view.superview)
        if (DPIsKind(view, DPDiaTabGroupView)) depth++;
    return depth;
}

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

static NSMenu *DPMenuFor(NSString *kind, NSString *tabTitle, NSString **error) {
    NSView *row = DPTabRow(tabTitle);
    if (!row) { *error = [NSString stringWithFormat:@"no sidebar tab titled \"%@\"", tabTitle]; return nil; }
    if ([kind isEqualToString:@"tab"]) {
        NSMenu *menu = DPMenuOfView(row);
        if (!menu) *error = @"tab has no menu";
        return menu;
    }
    NSView *group = DPGroupViewOf(row);
    if (!group) { *error = @"tab is not in a group"; return nil; }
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

static void DPRunItem(NSMenuItem *item) { [item.menu performActionForItemAtIndex:[item.menu indexOfItem:item]]; }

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

typedef void (^DPReplyBlock)(id res, NSString *err);

static NSMenuItem *DPItemFor(NSString *kind, NSString *tab, NSString *titles, NSString **error) {
    NSMenu *menu = DPMenuFor(kind, tab, error);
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

// Sets or clears the icon of the group that holds `tab`. The picker opens hidden, gets one press, and closes.
static void DPIcon(NSString *tab, NSString *icon, BOOL clear, DPReplyBlock reply) {
    NSString *error = nil;
    NSMenuItem *item = DPItemFor(@"group", tab, @"Add Icon…|Change Icon…", &error);
    if (!item) return reply(nil, error);
    NSWindow *window = DPSidebarWindow(tab);
    NSResponder *before = window.firstResponder;
    DPRunItem(item);
    __block NSWindow *picker = nil;
    DPPoll(1.5, ^BOOL { picker = DPVisiblePopover(); if (picker) picker.alphaValue = 0; return picker != nil; }, ^(BOOL opened) {
        if (!opened) { DPRestoreFocus(window, before); return reply(nil, @"the icon picker did not open"); }
        void (^close)(NSString *, NSString *) = ^(NSString *result, NSString *err) {
            id pop = DPAXFind(picker, ^BOOL(id el) { return [DPAXRole(el) isEqualToString:NSAccessibilityPopoverRole]; });
            if (!(pop && [pop respondsToSelector:@selector(accessibilityPerformCancel)] && [pop accessibilityPerformCancel])) [picker orderOut:nil];
            DPRestoreFocus(window, before);
            reply(result ? @{ @"icon": result } : nil, err);
        };
        BOOL (^isButton)(id, NSString *) = ^BOOL(id el, NSString *label) {
            return [DPAXRole(el) isEqualToString:NSAccessibilityButtonRole] && [DPAXLabel(el) isEqualToString:label];
        };
        if (clear) {
            id trash = DPAXFind(picker, ^BOOL(id el) { return isButton(el, @""); });
            if (!trash) return close(nil, @"no clear button: the group has no icon");
            [trash accessibilityPerformPress];
            return dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ close(@"cleared", nil); });
        }
        id tabRadio = DPAXFind(picker, ^BOOL(id el) { return [DPAXRole(el) isEqualToString:NSAccessibilityRadioButtonRole] && [DPAXLabel(el) isEqualToString:@"Icon"]; });
        if (tabRadio) [tabRadio accessibilityPerformPress];
        __block id button = nil;
        DPPoll(1.0, ^BOOL { button = DPAXFind(picker, ^BOOL(id el) { return isButton(el, icon); }); return button != nil; }, ^(BOOL found) {
            if (!found) return close(nil, [NSString stringWithFormat:@"no icon named %@", icon]);
            [button accessibilityPerformPress];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ close(icon, nil); });
        });
    });
}

static void DPHandle(NSDictionary *req, DPReplyBlock reply) {
    NSString *cmd = req[@"cmd"], *tab = [req[@"tab"] isKindOfClass:NSString.class] ? req[@"tab"] : nil;
    if ([cmd isEqualToString:@"ping"]) return reply(@{ @"version": DPHostVersion, @"pid": @(getpid()) }, nil);
    if ([cmd isEqualToString:@"rows"]) {
        NSMutableArray *out = [NSMutableArray array];
        for (NSView *row in DPAllTabRows()) {
            NSString *title = DPRowTitle(row);
            if (title) [out addObject:@{ @"title": title, @"depth": @(DPGroupDepth(row)) }];
        }
        return reply(out, nil);
    }
    if ([cmd isEqualToString:@"focus"]) {
        NSWindow *w = DPSidebarWindow(tab);
        NSResponder *r = w.firstResponder;
        return reply(@{ @"active": @(NSApp.isActive), @"window": w.title ?: @"", @"firstResponder": r ? NSStringFromClass(r.class) : @"" }, nil);
    }
    if (!tab) return reply(nil, @"tab is required");
    if ([cmd isEqualToString:@"nest"]) return DPNest(tab, reply);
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
        DPRunItem(item);
        DPRestoreFocus(window, before);
        return reply(@{ @"ran": ran }, nil);
    }
    reply(nil, [NSString stringWithFormat:@"unknown cmd %@", cmd]);
}

#pragma mark - Socket

static NSString *DPSocketPath(void) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/dia-bridge"];
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES
                                             attributes:@{ NSFilePosixPermissions: @0700 } error:nil];
    return [dir stringByAppendingPathComponent:@"host.sock"];
}

static void DPReply(int fd, NSDictionary *reply) {
    NSMutableData *data = [[NSJSONSerialization dataWithJSONObject:reply options:0 error:nil] mutableCopy];
    [data appendBytes:"\n" length:1];
    const uint8_t *bytes = data.bytes;
    size_t left = data.length;
    while (left) { ssize_t n = write(fd, bytes, left); if (n <= 0) break; bytes += n; left -= (size_t)n; }
}

static void DPServe(int fd) {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableData *buffer = [NSMutableData data];
        char chunk[4096];
        for (;;) {
            ssize_t n = read(fd, chunk, sizeof chunk);
            if (n <= 0) break;
            [buffer appendBytes:chunk length:(NSUInteger)n];
            for (;;) {
                NSRange nl = [buffer rangeOfData:[NSData dataWithBytes:"\n" length:1] options:0 range:NSMakeRange(0, buffer.length)];
                if (nl.location == NSNotFound) break;
                NSData *line = [buffer subdataWithRange:NSMakeRange(0, nl.location)];
                [buffer replaceBytesInRange:NSMakeRange(0, nl.location + 1) withBytes:NULL length:0];
                NSDictionary *req = [NSJSONSerialization JSONObjectWithData:line options:0 error:nil];
                id rid = [req isKindOfClass:NSDictionary.class] ? (req[@"id"] ?: NSNull.null) : NSNull.null;
                __block id res = nil; __block NSString *err = nil;
                if (![req isKindOfClass:NSDictionary.class]) err = @"bad json";
                else {
                    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        @try { DPHandle(req, ^(id r, NSString *e) { res = r; err = e; dispatch_semaphore_signal(sem); }); }
                        @catch (NSException *e) { err = e.reason ?: e.name; dispatch_semaphore_signal(sem); }
                    });
                    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(10 * NSEC_PER_SEC)))) err = @"AgentHost timed out";
                }
                DPReply(fd, err ? @{ @"id": rid, @"ok": @NO, @"err": err } : @{ @"id": rid, @"ok": @YES, @"res": res ?: NSNull.null });
            }
        }
        close(fd);
    });
}

static void DPStartHost(void) {
    NSString *path = DPSocketPath();
    unlink(path.fileSystemRepresentation);
    int listener = socket(AF_UNIX, SOCK_STREAM, 0);
    struct sockaddr_un addr = { .sun_family = AF_UNIX };
    strlcpy(addr.sun_path, path.fileSystemRepresentation, sizeof addr.sun_path);
    if (listener < 0 || bind(listener, (struct sockaddr *)&addr, (socklen_t)SUN_LEN(&addr)) || chmod(addr.sun_path, 0600) || listen(listener, 8)) {
        os_log(OS_LOG_DEFAULT, "AgentHost: cannot listen on %{public}@", path);
        if (listener >= 0) close(listener);
        return;
    }
    fcntl(listener, F_SETFD, FD_CLOEXEC);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        for (;;) {
            int fd = accept(listener, NULL, NULL);
            if (fd < 0) { if (errno == EINTR) continue; break; }
            uid_t uid; gid_t gid;
            if (getpeereid(fd, &uid, &gid) || uid != getuid()) { close(fd); continue; }
            fcntl(fd, F_SETFD, FD_CLOEXEC);
            DPServe(fd);
        }
    });
    os_log(OS_LOG_DEFAULT, "AgentHost: listening on %{public}@", path);
}

// scripts/install-tweak copies the dia-bridge extension here; Dia then loads it in every profile.
static NSString *DPExtensionFolder(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/dia-bridge/extension"];
}

static void DPInstallAgentHost(void) {
    NSString *extension = DPExtensionFolder();
    BOOL hasExtension = [NSFileManager.defaultManager fileExistsAtPath:[extension stringByAppendingPathComponent:@"manifest.json"]];
    if (!DPAgentHost.on) { if (hasExtension) DPDropExtension(extension); return; }
    if (hasExtension) DPLoadExtension(extension);
    DPOnLaunch(^{ DPStartHost(); });
}

DP_PATCH(DPAgentHost) {
    .key = @"agentHost",
    .defaultOn = YES,
    .title = @"dia-bridge Agent Host",
    .detail = @"Lets dia-bridge run sidebar menu items, such as a group's icon, without showing a menu. Listens only on a private socket for your own user.",
    .symbol = @"point.3.connected.trianglepath.dotted",
    .tint = @"systemOrangeColor",
    .section = @"Local",
    .relaunch = YES,
    .install = DPInstallAgentHost,
};

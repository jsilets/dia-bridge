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

static NSString *const DPHostVersion = @"0.1";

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

static void DPKeepFocus(void (^work)(void)) {
    NSWindow *key = NSApp.keyWindow;
    NSResponder *responder = key.firstResponder;
    work();
    if (!key || !responder) return;
    for (NSNumber *delay in @[ @0.15, @0.5, @1.2 ]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay.doubleValue * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (NSApp.keyWindow == key && key.firstResponder != responder) [key makeFirstResponder:responder];
        });
    }
}

#pragma mark - Commands

static id DPHandle(NSDictionary *req, NSString **error) {
    NSString *cmd = req[@"cmd"];
    if ([cmd isEqualToString:@"ping"]) return @{ @"version": DPHostVersion, @"pid": @(getpid()) };
    if ([cmd isEqualToString:@"rows"]) {
        NSMutableArray *out = [NSMutableArray array];
        for (NSView *row in DPAllTabRows()) {
            NSString *title = DPRowTitle(row);
            if (title) [out addObject:@{ @"title": title, @"depth": @(DPGroupDepth(row)) }];
        }
        return out;
    }
    if ([cmd isEqualToString:@"focus"]) {
        NSResponder *r = NSApp.keyWindow.firstResponder;
        return @{ @"active": @(NSApp.isActive), @"keyWindow": NSApp.keyWindow.title ?: @"", @"firstResponder": r ? NSStringFromClass(r.class) : @"" };
    }
    if ([cmd isEqualToString:@"items"] || [cmd isEqualToString:@"run"]) {
        NSString *kind = req[@"kind"] ?: @"tab", *tab = req[@"tab"];
        if (![tab isKindOfClass:NSString.class]) { *error = @"tab is required"; return nil; }
        NSMenu *menu = DPMenuFor(kind, tab, error);
        if (!menu) return nil;
        if ([cmd isEqualToString:@"items"]) { NSMutableArray *out = [NSMutableArray array]; DPListItems(menu, @"", out); return out; }
        NSArray *titles = [req[@"item"] componentsSeparatedByString:@"|"];
        NSMenuItem *item = titles.count ? DPFindItem(menu, titles) : nil;
        if (!item) { *error = [NSString stringWithFormat:@"no enabled menu item \"%@\"", req[@"item"]]; return nil; }
        NSString *ran = item.title;
        DPKeepFocus(^{ [item.menu performActionForItemAtIndex:[item.menu indexOfItem:item]]; });
        return @{ @"ran": ran };
    }
    *error = [NSString stringWithFormat:@"unknown cmd %@", cmd];
    return nil;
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
                else dispatch_sync(dispatch_get_main_queue(), ^{ @try { res = DPHandle(req, &err); } @catch (NSException *e) { err = e.reason ?: e.name; } });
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

static void DPInstallAgentHost(void) {
    if (!DPAgentHost.on) return;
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

// dia-bridge core: the AgentHost commands. AgentHost (tweak/AgentHost) loads this dylib at run
// time, so a change here needs no Dia relaunch. Build and load it with scripts/build-core.
#import "StdPatch/StdPatch.h"
#import <objc/runtime.h>
#include <os/log.h>

static NSString *const DPCoreVersionString = @"0.5.0";

typedef void (^DPReplyBlock)(id res, NSString *err);

// Keep in step with DPHostAPI in tweak/AgentHost/AgentHost.m.
typedef struct {
    int version;
    NSMenu *(*captureMenu)(void (^trigger)(void));
} DPHostAPI;

static DPHostAPI DPAPI;

// NSPopover show calls go through this hook. It is installed once per process; an old core stays
// loaded after a reload, so the hook's code stays valid.
//  - While dia-bridge runs an icon command, the picker is hidden before it draws, and an anchor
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

__attribute__((visibility("default"))) NSString *DPCoreInit(const DPHostAPI *api) {
    DPAPI = *api;
    DPInstallPopoverHook();
    return DPCoreVersionString;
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
static NSView *DPTabRowChecked(NSString *title, NSString **error) {
    NSMutableArray<NSView *> *hits = [NSMutableArray array];
    for (NSView *row in DPAllTabRows())
        if ([DPRowTitle(row) isEqualToString:title] && (DPWantDepth < 0 || DPGroupDepth(row) == DPWantDepth)) [hits addObject:row];
    if (hits.count == 1) return hits.firstObject;
    if (error) *error = hits.count ? [NSString stringWithFormat:@"%lu sidebar rows match that title; pass depth", (unsigned long)hits.count]
                                   : [NSString stringWithFormat:@"no sidebar tab titled \"%@\"", title];
    return nil;
}

static NSView *DPTabRow(NSString *title) { return DPTabRowChecked(title, NULL); }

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
    if (!menu) { os_log(OS_LOG_DEFAULT, "dia-bridge core: menu item has no menu"); return; }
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

// Sets or clears the icon of the group that holds `tab`. The picker opens hidden, gets one press, and closes.
static void DPIcon(NSString *tab, NSString *icon, BOOL clear, DPReplyBlock reply) {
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
        void (^close)(NSString *, NSString *) = ^(NSString *result, NSString *err) {
            DPIconInProgress = NO;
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

__attribute__((visibility("default"))) void DPCoreHandle(NSDictionary *req, DPReplyBlock reply) {
    DPWantDepth = [req[@"depth"] isKindOfClass:NSNumber.class] ? [req[@"depth"] integerValue] : -1;
    NSString *cmd = req[@"cmd"], *tab = [req[@"tab"] isKindOfClass:NSString.class] ? req[@"tab"] : nil;
    if ([cmd isEqualToString:@"rows"]) {
        NSMutableArray *out = [NSMutableArray array];
        for (NSView *row in DPAllTabRows()) {
            NSString *title = DPRowTitle(row);
            if (title) [out addObject:@{ @"title": title, @"depth": @(DPGroupDepth(row)), @"hidden": @(row.isHiddenOrHasHiddenAncestor) }];
        }
        return reply(out, nil);
    }
    // Diagnostic: how many views of each class the Dia windows hold. No titles, no page content.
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


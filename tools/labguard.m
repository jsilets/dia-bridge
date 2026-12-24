// labguard: keeps a lab Dia unseen from its first instruction, before AgentHost loads the core.
// Load it with DYLD_INSERT_LIBRARIES into an ad hoc signed lab copy (no hardened runtime).
// It acts only when the bundle id starts with "company.thebrowser.dia.lab", and it removes
// DYLD_INSERT_LIBRARIES at once, so Dia's helper processes do not load it.
//   clang -dynamiclib -fobjc-arc -arch arm64 -framework AppKit -o labguard.dylib tools/labguard.m
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#include <stdlib.h>

static IMP oInit, oOrderWindow, oSetAlpha, oActivate, oActivateIgnoring, oMakeKey, oUnhide, oPolicy;

static void G_orderWindow(NSWindow *self, SEL _cmd, NSWindowOrderingMode place, NSInteger other) {
    ((void (*)(id, SEL, CGFloat))oSetAlpha)(self, @selector(setAlphaValue:), 0);
    self.ignoresMouseEvents = YES;
    if (place == NSWindowAbove) { place = NSWindowBelow; other = 0; }
    ((void (*)(id, SEL, NSWindowOrderingMode, NSInteger))oOrderWindow)(self, _cmd, place, other);
}
static id G_init(NSWindow *self, SEL _cmd, NSRect r, NSWindowStyleMask m, NSBackingStoreType b, BOOL d) {
    self = ((id (*)(id, SEL, NSRect, NSWindowStyleMask, NSBackingStoreType, BOOL))oInit)(self, _cmd, r, m, b, d);
    if (self) { ((void (*)(id, SEL, CGFloat))oSetAlpha)(self, @selector(setAlphaValue:), 0); self.ignoresMouseEvents = YES; }
    return self;
}
static void G_setAlpha(NSWindow *self, SEL _cmd, CGFloat a) { ((void (*)(id, SEL, CGFloat))oSetAlpha)(self, _cmd, 0); }
static void G_makeKey(NSWindow *self, SEL _cmd) {}
static void G_activate(NSApplication *self, SEL _cmd) {}
static void G_activateIgnoring(NSApplication *self, SEL _cmd, BOOL f) {}
static void G_unhide(NSApplication *self, SEL _cmd, id sender) {}

// A regular app becomes active when it finishes launching. An accessory app does not, and it has no Dock icon or menu bar.
static BOOL G_policy(NSApplication *self, SEL _cmd, NSApplicationActivationPolicy p) { return ((BOOL (*)(id, SEL, NSInteger))oPolicy)(self, _cmd, NSApplicationActivationPolicyAccessory); }

static void swap(Class c, SEL s, IMP n, IMP *o) { Method m = class_getInstanceMethod(c, s); if (m) *o = method_setImplementation(m, n); }

__attribute__((constructor)) static void labguard(void) {
    unsetenv("DYLD_INSERT_LIBRARIES");
    NSString *bid = NSBundle.mainBundle.bundleIdentifier;
    if (![bid hasPrefix:@"company.thebrowser.dia.lab"]) return;
    swap(NSWindow.class, @selector(initWithContentRect:styleMask:backing:defer:), (IMP)G_init, &oInit);
    swap(NSWindow.class, @selector(orderWindow:relativeTo:), (IMP)G_orderWindow, &oOrderWindow);
    swap(NSWindow.class, @selector(setAlphaValue:), (IMP)G_setAlpha, &oSetAlpha);
    swap(NSWindow.class, @selector(makeKeyWindow), (IMP)G_makeKey, &oMakeKey);
    swap(NSApplication.class, @selector(activate), (IMP)G_activate, &oActivate);
    swap(NSApplication.class, @selector(activateIgnoringOtherApps:), (IMP)G_activateIgnoring, &oActivateIgnoring);
    swap(NSApplication.class, @selector(setActivationPolicy:), (IMP)G_policy, &oPolicy);
    swap(NSApplication.class, @selector(unhide:), (IMP)G_unhide, &oUnhide);
}

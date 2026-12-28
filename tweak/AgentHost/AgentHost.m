// AgentHost: a local DiaTweaks tweak that lets dia-browser-use run Dia's own sidebar menu items
// (group icon, nested group, separate, color, move) without showing a menu. A shown menu brings
// Dia's window to the front; a menu item run from code does not.
//
// AgentHost itself is small and stable: the socket, `ping`, `reload`, and a hook that catches a
// menu before Dia shows it. The commands live in a core dylib (dia-browser-use/core/Core.m) that
// AgentHost loads from ~/Library/Application Support/dia-browser-use/core/ at launch and on `reload`.
// So a change to the commands needs no Dia relaunch.
//
// Protocol: one JSON object per line on the Unix socket
//   ~/Library/Application Support/dia-browser-use/host.sock   (mode 0600, same-user peers only)
// Requests:  {"id":1,"cmd":"ping"}  {"id":2,"cmd":"reload"}  anything else goes to the core.
// Replies:   {"id":N,"ok":true,"res":...} or {"id":N,"ok":false,"err":"..."}
#import "StdPatch/StdPatch.h"
#import <objc/runtime.h>
#include <dlfcn.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <sys/stat.h>
#include <os/log.h>

extern DPPatch DPAgentHost;

static NSString *const DPHostVersion = @"0.5";

typedef void (^DPReplyBlock)(id res, NSString *err);

// Keep in step with DPHostAPI in core/Core.m.
typedef struct {
    int version;
    NSMenu *(*captureMenu)(void (^trigger)(void));
} DPHostAPI;

typedef void (*DPCoreHandleFn)(NSDictionary *req, DPReplyBlock reply);
typedef NSString *(*DPCoreInitFn)(const DPHostAPI *api);

#pragma mark - Catch a menu before it shows

// Dia builds a group's menu in rightMouseDown: and pops it up at once. While capturing, the pop-up
// methods keep the menu and show nothing.
static BOOL DPCapturing;
static NSMenu *DPCaptured;

static BOOL DPMenu_popUp(NSMenu *self, SEL _cmd, NSMenuItem *item, NSPoint location, NSView *view) {
    if (DPCapturing) { DPCaptured = self; return NO; }
    return DPCallOriginal(DPMenu_popUp, self, item, location, view);
}

static void DPMenu_popUpContext(id self, SEL _cmd, NSMenu *menu, NSEvent *event, NSView *view) {
    if (DPCapturing) { DPCaptured = menu; return; }
    DPCallOriginal(DPMenu_popUpContext, self, menu, event, view);
}

static NSMenu *DPCaptureMenu(void (^trigger)(void)) {
    DPCapturing = YES;
    DPCaptured = nil;
    @try { trigger(); }
    @finally { DPCapturing = NO; }
    NSMenu *menu = DPCaptured;
    DPCaptured = nil;
    return menu;
}

static const DPHostAPI DPAPI = { .version = 1, .captureMenu = DPCaptureMenu };

#pragma mark - Core

static DPCoreHandleFn DPCore;
static NSString *DPCoreName, *DPCoreVersion;

static NSString *DPSupportDir(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/dia-browser-use"];
}

// Loads the newest core-*.dylib. The file must belong to this user and be writable only by them.
static NSString *DPLoadCore(void) {
    NSString *dir = [DPSupportDir() stringByAppendingPathComponent:@"core"];
    NSArray *names = [[NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:nil]
        filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF BEGINSWITH 'core-' AND SELF ENDSWITH '.dylib'"]];
    NSString *name = [names sortedArrayUsingSelector:@selector(compare:)].lastObject;
    if (!name) return @"no core dylib";
    if ([name isEqualToString:DPCoreName]) return nil;
    NSString *path = [dir stringByAppendingPathComponent:name];
    struct stat st;
    if (stat(path.fileSystemRepresentation, &st) || st.st_uid != getuid() || (st.st_mode & 022)) return @"core dylib has unsafe owner or mode";
    void *image = dlopen(path.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
    if (!image) return [NSString stringWithFormat:@"dlopen: %s", dlerror()];
    DPCoreInitFn init = (DPCoreInitFn)dlsym(image, "DPCoreInit");
    DPCoreHandleFn handle = (DPCoreHandleFn)dlsym(image, "DPCoreHandle");
    if (!init || !handle) return @"core dylib lacks DPCoreInit or DPCoreHandle";
    DPCoreVersion = init(&DPAPI);
    DPCore = handle;
    DPCoreName = name;
    return nil;
}

static void DPHandle(NSDictionary *req, DPReplyBlock reply) {
    NSString *cmd = req[@"cmd"];
    if ([cmd isEqualToString:@"ping"])
        return reply(@{ @"version": DPHostVersion, @"core": DPCoreName ?: @"", @"coreVersion": DPCoreVersion ?: @"", @"pid": @(getpid()) }, nil);
    if ([cmd isEqualToString:@"reload"]) {
        NSString *err = DPLoadCore();
        return err ? reply(nil, err) : reply(@{ @"core": DPCoreName, @"coreVersion": DPCoreVersion ?: @"" }, nil);
    }
    if (!DPCore) {
        NSString *err = DPLoadCore();
        if (!DPCore) return reply(nil, err ?: @"no core");
    }
    DPCore(req, reply);
}

#pragma mark - Socket

static NSString *DPSocketPath(void) {
    NSString *dir = DPSupportDir();
    [NSFileManager.defaultManager createDirectoryAtPath:dir withIntermediateDirectories:YES
                                             attributes:@{ NSFilePosixPermissions: @0700 } error:nil];
    return [dir stringByAppendingPathComponent:@"host.sock"];
}

static void DPReply(int fd, NSDictionary *reply) {
    // An unencodable value throws in NSJSONSerialization, and an uncaught throw aborts Dia.
    NSData *json = nil;
    @try { if ([NSJSONSerialization isValidJSONObject:reply]) json = [NSJSONSerialization dataWithJSONObject:reply options:0 error:nil]; }
    @catch (NSException *e) {}
    if (!json) json = [@"{\"ok\":false,\"error\":\"the reply was not valid JSON\"}" dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableData *data = [json mutableCopy];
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

// scripts/install-tweak copies the dia-browser-use extension here; Dia then loads it in every profile.
static NSString *DPExtensionFolder(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/dia-browser-use/extension"];
}

static void DPInstallAgentHost(void) {
    NSString *extension = DPExtensionFolder();
    BOOL hasExtension = [NSFileManager.defaultManager fileExistsAtPath:[extension stringByAppendingPathComponent:@"manifest.json"]];
    if (!DPAgentHost.on) { if (hasExtension) DPDropExtension(extension); return; }
    if (hasExtension) DPLoadExtension(extension);
    // No yellow "started debugging this browser" bar. The toolbar logo and the agent groups show
    // agent work instead. JavaScript from Apple Events lets the core run scripts in a tab.
    DPAddLaunchFlag(@"--silent-debugger-extension-api");
    DPAddLaunchFlag(@"--enable-applescript-javascript");
    DPHook("NSMenu", @selector(popUpMenuPositioningItem:atLocation:inView:), (IMP)DPMenu_popUp);
    DPHookClass(object_getClass(NSMenu.class), @selector(popUpContextMenu:withEvent:forView:), (IMP)DPMenu_popUpContext);
    DPOnLaunch(^{ DPLoadCore(); DPStartHost(); });
}

DP_PATCH(DPAgentHost) {
    .key = @"agentHost",
    .defaultOn = YES,
    .title = @"dia-browser-use Agent Host",
    .detail = @"Lets dia-browser-use run sidebar menu items, such as a group's icon, without showing a menu. Listens only on a private socket for your own user.",
    .symbol = @"point.3.connected.trianglepath.dotted",
    .tint = @"systemOrangeColor",
    .section = @"Local",
    .relaunch = YES,
    .install = DPInstallAgentHost,
};

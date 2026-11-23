// MoonshineAWDLHelper
//
// A small root LaunchDaemon that keeps Apple Wireless Direct Link (awdl0)
// down while Moonshine is streaming. AWDL powers AirDrop, AirPlay, Sidecar
// and Universal Control, and it periodically hops the Wi-Fi radio off the
// infrastructure channel, which shows up as stutter and latency spikes.
//
// Design:
// - Each XPC connection can hold one lease. While any lease is held, awdl0 is
//   kept down. macOS will try to bring it back up, so we watch the routing
//   socket for interface changes (plus a 1 second poll as a backstop) and
//   bring it down again.
// - When the last lease is released (or its connection dies), awdl0 is
//   brought back up, but only if we were the ones that brought it down.
// - Before touching the interface we write a state file. If we crash, launchd
//   restarts us (KeepAlive/SuccessfulExit=false) and we restore AWDL before
//   accepting clients.
// - The helper only ever toggles IFF_UP on awdl0. It accepts no paths,
//   commands or arguments from clients.

#import <Foundation/Foundation.h>
#import <Security/Security.h>

#include <errno.h>
#include <fcntl.h>
#include <net/if.h>
#include <net/route.h>
#include <os/log.h>
#include <signal.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/sockio.h>
#include <sys/stat.h>
#include <unistd.h>

#import "AWDLHelperProtocol.h"

#define AWDL_INTERFACE "awdl0"
#define STATE_FILE_PATH "/var/db/" AWDL_HELPER_LABEL ".state"

// Exit after this long without clients so the daemon doesn't linger
#define IDLE_EXIT_SECONDS 30

static os_log_t s_Log;
static NSString* s_ClientRequirement;

// All state below is only accessed on s_Queue
static dispatch_queue_t s_Queue;
static int s_IoctlSocket = -1;
static NSUInteger s_LeaseCount;
static NSUInteger s_ConnectionCount;
static BOOL s_WeDisabledAwdl;
static dispatch_source_t s_RouteSource;
static dispatch_source_t s_PollTimer;
static dispatch_source_t s_IdleTimer;

static BOOL getAwdlFlags(short* flags)
{
    struct ifreq ifr = {};
    strlcpy(ifr.ifr_name, AWDL_INTERFACE, sizeof(ifr.ifr_name));
    if (ioctl(s_IoctlSocket, SIOCGIFFLAGS, &ifr) < 0) {
        os_log_error(s_Log, "SIOCGIFFLAGS failed: %{errno}d", errno);
        return NO;
    }

    *flags = ifr.ifr_flags;
    return YES;
}

static BOOL setAwdlUp(BOOL up)
{
    struct ifreq ifr = {};
    strlcpy(ifr.ifr_name, AWDL_INTERFACE, sizeof(ifr.ifr_name));
    if (ioctl(s_IoctlSocket, SIOCGIFFLAGS, &ifr) < 0) {
        os_log_error(s_Log, "SIOCGIFFLAGS failed: %{errno}d", errno);
        return NO;
    }

    if (up) {
        ifr.ifr_flags |= IFF_UP;
    }
    else {
        ifr.ifr_flags &= ~IFF_UP;
    }

    if (ioctl(s_IoctlSocket, SIOCSIFFLAGS, &ifr) < 0) {
        os_log_error(s_Log, "SIOCSIFFLAGS failed: %{errno}d", errno);
        return NO;
    }

    return YES;
}

static BOOL writeStateFile(void)
{
    int fd = open(STATE_FILE_PATH, O_WRONLY | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) {
        os_log_error(s_Log, "Failed to create state file: %{errno}d", errno);
        return NO;
    }

    BOOL ok = write(fd, "1\n", 2) == 2 && fsync(fd) == 0;
    close(fd);
    return ok;
}

static BOOL stateFileExists(void)
{
    struct stat st;
    return lstat(STATE_FILE_PATH, &st) == 0;
}

static void restoreAwdl(void)
{
    if (s_WeDisabledAwdl) {
        if (!setAwdlUp(YES)) {
            // Leave the state file in place so we try again on next launch
            return;
        }

        os_log(s_Log, "AWDL restored");
        s_WeDisabledAwdl = NO;
    }

    unlink(STATE_FILE_PATH);
}

static void enforceAwdlDown(void)
{
    short flags;
    if (s_LeaseCount == 0 || !getAwdlFlags(&flags) || !(flags & IFF_UP)) {
        return;
    }

    os_log(s_Log, "awdl0 was brought back up; disabling it again");
    setAwdlUp(NO);
}

static void handleRouteMessages(int fd)
{
    // Route sockets return one message per read
    union {
        struct if_msghdr ifm;
        char buf[2048];
    } msg;
    unsigned int awdlIndex = if_nametoindex(AWDL_INTERFACE);
    BOOL awdlChanged = NO;

    for (;;) {
        ssize_t len = read(fd, &msg, sizeof(msg));
        if (len < 0) {
            break;
        }

        if (len >= (ssize_t)sizeof(msg.ifm) &&
                msg.ifm.ifm_type == RTM_IFINFO &&
                msg.ifm.ifm_index == awdlIndex) {
            awdlChanged = YES;
        }
    }

    if (awdlChanged) {
        enforceAwdlDown();
    }
}

static void startMonitoring(void)
{
    int routeSocket = socket(PF_ROUTE, SOCK_RAW, AF_UNSPEC);
    if (routeSocket >= 0) {
        fcntl(routeSocket, F_SETFL, fcntl(routeSocket, F_GETFL) | O_NONBLOCK);

        s_RouteSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, routeSocket, 0, s_Queue);
        dispatch_source_set_event_handler(s_RouteSource, ^{
            handleRouteMessages(routeSocket);
        });
        dispatch_source_set_cancel_handler(s_RouteSource, ^{
            close(routeSocket);
        });
        dispatch_resume(s_RouteSource);
    }
    else {
        os_log_error(s_Log, "Failed to open routing socket: %{errno}d", errno);
    }

    // Backstop in case we miss a routing message
    s_PollTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, s_Queue);
    dispatch_source_set_timer(s_PollTimer,
                              dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC),
                              NSEC_PER_SEC,
                              100 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(s_PollTimer, ^{
        enforceAwdlDown();
    });
    dispatch_resume(s_PollTimer);
}

static void stopMonitoring(void)
{
    if (s_RouteSource != nil) {
        dispatch_source_cancel(s_RouteSource);
        s_RouteSource = nil;
    }
    if (s_PollTimer != nil) {
        dispatch_source_cancel(s_PollTimer);
        s_PollTimer = nil;
    }
}

static NSString* acquireLease(void)
{
    if (s_LeaseCount++ > 0) {
        return nil;
    }

    short flags;
    if (!getAwdlFlags(&flags)) {
        s_LeaseCount--;
        return @"The AWDL interface could not be found";
    }

    if (flags & IFF_UP) {
        if (!writeStateFile()) {
            s_LeaseCount--;
            return @"Failed to record AWDL state";
        }
        if (!setAwdlUp(NO)) {
            unlink(STATE_FILE_PATH);
            s_LeaseCount--;
            return @"Failed to disable AWDL";
        }

        s_WeDisabledAwdl = YES;
        os_log(s_Log, "AWDL disabled");
    }
    else {
        // Someone else already has it down. Keep it down while streaming,
        // but don't bring it up afterwards.
        os_log(s_Log, "AWDL was already disabled");
    }

    startMonitoring();
    return nil;
}

static void releaseLease(void)
{
    if (s_LeaseCount == 0 || --s_LeaseCount > 0) {
        return;
    }

    stopMonitoring();
    restoreAwdl();
}

static void updateIdleTimer(void)
{
    if (s_ConnectionCount > 0) {
        if (s_IdleTimer != nil) {
            dispatch_source_cancel(s_IdleTimer);
            s_IdleTimer = nil;
        }
        return;
    }

    if (s_IdleTimer != nil) {
        return;
    }

    s_IdleTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, s_Queue);
    dispatch_source_set_timer(s_IdleTimer,
                              dispatch_time(DISPATCH_TIME_NOW, IDLE_EXIT_SECONDS * NSEC_PER_SEC),
                              DISPATCH_TIME_FOREVER,
                              NSEC_PER_SEC);
    dispatch_source_set_event_handler(s_IdleTimer, ^{
        if (s_ConnectionCount == 0 && s_LeaseCount == 0 && !stateFileExists()) {
            exit(EXIT_SUCCESS);
        }
    });
    dispatch_resume(s_IdleTimer);
}

static NSString* buildClientRequirement(void)
{
    NSString* teamId = nil;
    SecCodeRef selfCode = NULL;
    SecStaticCodeRef staticCode = NULL;
    CFDictionaryRef info = NULL;

    if (SecCodeCopySelf(kSecCSDefaultFlags, &selfCode) == errSecSuccess &&
            SecCodeCopyStaticCode(selfCode, kSecCSDefaultFlags, &staticCode) == errSecSuccess &&
            SecCodeCopySigningInformation(staticCode, kSecCSSigningInformation, &info) == errSecSuccess) {
        teamId = [((__bridge NSDictionary*)info)[(__bridge NSString*)kSecCodeInfoTeamIdentifier] copy];
    }

    if (info != NULL) {
        CFRelease(info);
    }
    if (staticCode != NULL) {
        CFRelease(staticCode);
    }
    if (selfCode != NULL) {
        CFRelease(selfCode);
    }

    if (teamId.length == 0) {
        // Development builds are ad-hoc signed so there's nothing to pin to.
        // The only capability exposed is "keep AWDL down while connected".
        os_log_error(s_Log, "Helper has no Team ID; client code signature will not be validated");
        return nil;
    }

    return [NSString stringWithFormat:@"anchor apple generic and identifier \"%s\" and certificate leaf[subject.OU] = \"%@\"",
            AWDL_HELPER_CLIENT_IDENTIFIER, teamId];
}

@interface AWDLLease : NSObject <AWDLHelperProtocol>
// Only accessed on s_Queue
@property (nonatomic) BOOL held;
- (void)releaseIfHeld;
@end

@implementation AWDLLease

- (void)acquireLeaseWithReply:(void (^)(BOOL, NSString*))reply
{
    dispatch_async(s_Queue, ^{
        if (self.held) {
            reply(YES, nil);
            return;
        }

        NSString* error = acquireLease();
        self.held = error == nil;
        reply(error == nil, error);
    });
}

- (void)releaseIfHeld
{
    if (self.held) {
        self.held = NO;
        releaseLease();
    }
}

@end

@interface HelperListenerDelegate : NSObject <NSXPCListenerDelegate>
@end

@implementation HelperListenerDelegate

- (BOOL)listener:(NSXPCListener*)listener shouldAcceptNewConnection:(NSXPCConnection*)connection
{
    if (s_ClientRequirement != nil) {
        [connection setCodeSigningRequirement:s_ClientRequirement];
    }

    AWDLLease* lease = [AWDLLease new];
    connection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(AWDLHelperProtocol)];
    connection.exportedObject = lease;
    connection.invalidationHandler = ^{
        dispatch_async(s_Queue, ^{
            [lease releaseIfHeld];
            s_ConnectionCount--;
            updateIdleTimer();
        });
    };

    dispatch_sync(s_Queue, ^{
        s_ConnectionCount++;
        updateIdleTimer();
    });

    [connection resume];
    return YES;
}

@end

int main(void)
{
    @autoreleasepool {
        s_Log = os_log_create(AWDL_HELPER_LABEL, "helper");
        s_Queue = dispatch_queue_create(AWDL_HELPER_LABEL ".state", DISPATCH_QUEUE_SERIAL);

        s_IoctlSocket = socket(AF_INET, SOCK_DGRAM, 0);
        if (s_IoctlSocket < 0) {
            os_log_error(s_Log, "Failed to create ioctl socket: %{errno}d", errno);
            return EXIT_FAILURE;
        }

        s_ClientRequirement = buildClientRequirement();

        dispatch_sync(s_Queue, ^{
            // Restore AWDL if a previous instance died while holding it down
            if (stateFileExists()) {
                os_log(s_Log, "Recovering AWDL state from a previous run");
                s_WeDisabledAwdl = YES;
                restoreAwdl();
            }

            updateIdleTimer();
        });

        // launchd sends SIGTERM when the helper is unregistered or at shutdown
        signal(SIGTERM, SIG_IGN);
        dispatch_source_t sigtermSource = dispatch_source_create(DISPATCH_SOURCE_TYPE_SIGNAL, SIGTERM, 0, s_Queue);
        dispatch_source_set_event_handler(sigtermSource, ^{
            stopMonitoring();
            s_LeaseCount = 0;
            restoreAwdl();
            exit(EXIT_SUCCESS);
        });
        dispatch_resume(sigtermSource);

        HelperListenerDelegate* delegate = [HelperListenerDelegate new];
        NSXPCListener* listener = [[NSXPCListener alloc] initWithMachServiceName:@AWDL_HELPER_LABEL];
        listener.delegate = delegate;
        [listener resume];

        dispatch_main();
    }
}

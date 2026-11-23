#pragma once

#import <Foundation/Foundation.h>

// Shared between Moonshine and MoonshineAWDLHelper. The helper is a root
// LaunchDaemon registered with SMAppService that holds the AWDL interface
// (awdl0) down while at least one Moonshine stream holds a lease.
//
// A lease is tied to the lifetime of the XPC connection. Invalidating the
// connection (or the client process exiting) releases it, so a crashed client
// can never leave AWDL disabled.

#define AWDL_HELPER_LABEL "com.mroiban.Moonshine.AWDLHelper"
#define AWDL_HELPER_PLIST_NAME AWDL_HELPER_LABEL ".plist"
#define AWDL_HELPER_CLIENT_IDENTIFIER "com.mroiban.Moonshine"

NS_ASSUME_NONNULL_BEGIN

@protocol AWDLHelperProtocol

// Takes a lease on AWDL suppression for this connection. Calling this
// more than once on the same connection is a no-op.
- (void)acquireLeaseWithReply:(void (^)(BOOL success, NSString* _Nullable error))reply;

@end

NS_ASSUME_NONNULL_END

#import <Foundation/Foundation.h>
#import <ServiceManagement/ServiceManagement.h>

#include <QGuiApplication>
#include <QtDebug>

#include "awdlsuppressor.h"

#import "AWDLHelperProtocol.h"

static SMAppService* getHelperService()
{
    return [SMAppService daemonServiceWithPlistName:@AWDL_HELPER_PLIST_NAME];
}

AwdlSuppressor::AwdlSuppressor()
    : m_Status(HS_NOT_REGISTERED),
      m_Connection(nullptr)
{
    refreshStatus();

    // The helper is approved in System Settings, so check again when we regain focus
    if (qGuiApp != nullptr) {
        connect(qGuiApp, &QGuiApplication::applicationStateChanged,
                this, [this](Qt::ApplicationState state) {
                    if (state == Qt::ApplicationActive) {
                        refreshStatus();
                    }
                });
    }
}

void AwdlSuppressor::setStatus(HelperStatus status, const QString& error)
{
    if (m_Status != status || m_LastError != error) {
        m_Status = status;
        m_LastError = error;
        emit helperStatusChanged();
    }
}

void AwdlSuppressor::refreshStatus()
{
    @autoreleasepool {
        HelperStatus status;
        switch (getHelperService().status) {
        case SMAppServiceStatusEnabled:
            status = HS_ENABLED;
            break;
        case SMAppServiceStatusRequiresApproval:
            status = HS_REQUIRES_APPROVAL;
            break;
        // Daemons that have never been registered report NotFound rather
        // than NotRegistered, so treat them the same. A genuinely missing
        // helper will surface as an error from registerHelper().
        case SMAppServiceStatusNotFound:
        case SMAppServiceStatusNotRegistered:
        default:
            status = HS_NOT_REGISTERED;
            break;
        }

        // Keep the last error around until the status changes
        setStatus(status, status == m_Status ? m_LastError : QString());
    }
}

void AwdlSuppressor::registerHelper()
{
    @autoreleasepool {
        SMAppService* service = getHelperService();
        NSError* error = nil;
        QString errorString;

        if (![service registerAndReturnError:&error]) {
            errorString = QString::fromNSString(error.localizedDescription);
            qWarning() << "Failed to register AWDL helper:" << errorString;
        }

        refreshStatus();
        setStatus(m_Status, errorString);

        // A newly registered daemon must be approved by the user
        if (m_Status == HS_REQUIRES_APPROVAL) {
            [SMAppService openSystemSettingsLoginItems];
        }
    }
}

void AwdlSuppressor::unregisterHelper()
{
    release();

    @autoreleasepool {
        NSError* error = nil;
        QString errorString;

        if (![getHelperService() unregisterAndReturnError:&error]) {
            errorString = QString::fromNSString(error.localizedDescription);
            qWarning() << "Failed to unregister AWDL helper:" << errorString;
        }

        refreshStatus();
        setStatus(m_Status, errorString);
    }
}

void AwdlSuppressor::openLoginItemsSettings()
{
    [SMAppService openSystemSettingsLoginItems];
}

void AwdlSuppressor::acquire()
{
    if (m_Connection != nullptr) {
        return;
    }

    refreshStatus();
    if (m_Status != HS_ENABLED) {
        qInfo() << "AWDL helper is not enabled; AWDL will not be suppressed";
        return;
    }

    NSXPCConnection* connection = [[NSXPCConnection alloc] initWithMachServiceName:@AWDL_HELPER_LABEL
                                                                           options:NSXPCConnectionPrivileged];
    connection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(AWDLHelperProtocol)];
    connection.interruptionHandler = ^{
        // The helper exited and restored AWDL. launchd will relaunch it
        // on our next message, so take the lease again.
        dispatch_async(dispatch_get_main_queue(), ^{
            qWarning() << "AWDL helper was interrupted; reacquiring lease";
            AwdlSuppressor::get()->sendAcquire();
        });
    };

    // Owned by m_Connection until release()
    m_Connection = connection;
    [connection resume];

    sendAcquire();
}

void AwdlSuppressor::sendAcquire()
{
    if (m_Connection == nullptr) {
        return;
    }

    NSXPCConnection* connection = (NSXPCConnection*)m_Connection;
    id<AWDLHelperProtocol> helper = [connection remoteObjectProxyWithErrorHandler:^(NSError* error) {
        qWarning() << "AWDL helper connection failed:" << QString::fromNSString(error.localizedDescription);
    }];

    [helper acquireLeaseWithReply:^(BOOL success, NSString* error) {
        if (success) {
            qInfo() << "AWDL suppressed while streaming";
        }
        else {
            qWarning() << "AWDL helper failed to suppress AWDL:" << QString::fromNSString(error);
        }
    }];
}

void AwdlSuppressor::release()
{
    if (m_Connection == nullptr) {
        return;
    }

    // Invalidating the connection releases our lease in the helper
    NSXPCConnection* connection = (NSXPCConnection*)m_Connection;
    m_Connection = nullptr;
    [connection invalidate];
    [connection release];

    qInfo() << "AWDL suppression released";
}

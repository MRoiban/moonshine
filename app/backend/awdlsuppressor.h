#pragma once

#include <QObject>

// Manages the macOS AWDL helper daemon, which keeps AWDL (AirDrop, AirPlay,
// Sidecar, Universal Control) from hopping the Wi-Fi radio off-channel while
// streaming. On other platforms, every operation is a no-op.
class AwdlSuppressor : public QObject
{
    Q_OBJECT

public:
    enum HelperStatus
    {
        HS_UNSUPPORTED,
        HS_NOT_REGISTERED,
        HS_REQUIRES_APPROVAL,
        HS_ENABLED,
    };
    Q_ENUM(HelperStatus)

    Q_PROPERTY(HelperStatus helperStatus READ helperStatus NOTIFY helperStatusChanged)
    Q_PROPERTY(QString lastError READ lastError NOTIFY helperStatusChanged)

    static AwdlSuppressor* get();

    HelperStatus helperStatus() const { return m_Status; }
    QString lastError() const { return m_LastError; }

    Q_INVOKABLE void refreshStatus();

    // Registers the helper with launchd. The user must then approve it
    // under System Settings > General > Login Items.
    Q_INVOKABLE void registerHelper();
    Q_INVOKABLE void unregisterHelper();
    Q_INVOKABLE void openLoginItemsSettings();

    // Called on the main thread when a stream starts and stops. A lease is
    // held for as long as the XPC connection to the helper is open.
    void acquire();
    void release();

signals:
    void helperStatusChanged();

private:
    AwdlSuppressor();

    void setStatus(HelperStatus status, const QString& error = QString());
    void sendAcquire();

    HelperStatus m_Status;
    QString m_LastError;
    void* m_Connection;
};

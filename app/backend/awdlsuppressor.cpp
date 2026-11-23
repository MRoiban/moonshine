#include "awdlsuppressor.h"

AwdlSuppressor* AwdlSuppressor::get()
{
    static AwdlSuppressor* s_Instance = new AwdlSuppressor();
    return s_Instance;
}

// The macOS implementation lives in awdlsuppressor_mac.mm
#ifndef Q_OS_DARWIN

AwdlSuppressor::AwdlSuppressor()
    : m_Status(HS_UNSUPPORTED),
      m_Connection(nullptr)
{
}

void AwdlSuppressor::refreshStatus() {}
void AwdlSuppressor::registerHelper() {}
void AwdlSuppressor::unregisterHelper() {}
void AwdlSuppressor::openLoginItemsSettings() {}
void AwdlSuppressor::acquire() {}
void AwdlSuppressor::release() {}

#endif

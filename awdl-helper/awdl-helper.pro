# Root LaunchDaemon that keeps AWDL down while Moonshine is streaming.
# It is embedded in Moonshine.app and registered with SMAppService.

TEMPLATE = app
TARGET = MoonshineAWDLHelper

CONFIG -= qt app_bundle
CONFIG += console

# Include global qmake defs
include(../globaldefs.pri)

QMAKE_MACOSX_DEPLOYMENT_TARGET = 13.0
QMAKE_OBJECTIVE_CFLAGS += -fobjc-arc

LIBS += -framework Foundation -framework Security

OBJECTIVE_SOURCES += main.m

HEADERS += AWDLHelperProtocol.h

DISTFILES += com.mroiban.Moonshine.AWDLHelper.plist

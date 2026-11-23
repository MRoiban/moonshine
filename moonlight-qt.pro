TEMPLATE = subdirs
SUBDIRS = \
    moonlight-common-c \
    qmdnsengine \
    app \
    h264bitstream \
    imgui

# Build the dependencies in parallel before the final app
app.depends = qmdnsengine moonlight-common-c h264bitstream imgui
win32:!winrt {
    SUBDIRS += AntiHooking
    app.depends += AntiHooking
}
macx {
    SUBDIRS += awdl-helper
    app.depends += awdl-helper
}

# Support debug and release builds from command line for CI
CONFIG += debug_and_release

macx:!no-release-dmg {
    release.commands += $$PWD/scripts/generate-dmg.sh Release
}

# Run our compile tests
load(configure)
qtCompileTest(SL)
qtCompileTest(EGL)

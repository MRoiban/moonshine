QT -= gui
CONFIG += console c++17
CONFIG -= app_bundle
TARGET = test-micsender
INCLUDEPATH += $$PWD/../app/streaming/audio $$PWD/../moonlight-common-c
SOURCES += test_micsender.cpp ../app/streaming/audio/micsender.cpp
macx {
    INCLUDEPATH += $$PWD/../libs/mac/include $$PWD/../libs/mac/include/SDL2
    LIBS += -L$$PWD/../libs/mac/lib -lSDL2 -lopus.0
    QMAKE_RPATHDIR += $$PWD/../libs/mac/lib
} else {
    CONFIG += link_pkgconfig
    PKGCONFIG += sdl2 opus
}

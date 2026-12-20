#pragma once

#include <QObject>
#include <QRect>
#include <QQmlEngine>
#include <QString>

class StreamingPreferences : public QObject
{
    Q_OBJECT

public:
    static StreamingPreferences* get(QQmlEngine *qmlEngine = nullptr);

    Q_INVOKABLE static int
    getDefaultBitrate(int width, int height, int fps, bool yuv444);

    Q_INVOKABLE QStringList getMicCaptureDeviceNames() const;
    Q_INVOKABLE void save();

    void reload();

    enum AudioRenderer
    {
        AUDIO_RENDERER_COREAUDIO,
        AUDIO_RENDERER_SDL
    };
    Q_ENUM(AudioRenderer)

    enum AudioConfig
    {
        AC_STEREO,
        AC_51_SURROUND,
        AC_71_SURROUND
    };
    Q_ENUM(AudioConfig)

    enum SpatialAudioConfig
    {
        SAC_FIXED,
        SAC_HEAD_TRACKED,
        SAC_DISABLED
    };
    Q_ENUM(SpatialAudioConfig)

    enum VideoCodecConfig
    {
        VCC_AUTO,
        VCC_FORCE_H264,
        VCC_FORCE_HEVC,
        VCC_FORCE_HEVC_HDR_DEPRECATED, // Kept for backwards compatibility
        VCC_FORCE_AV1
    };
    Q_ENUM(VideoCodecConfig)

    enum VideoDecoderSelection
    {
        VDS_AUTO,
        VDS_FORCE_HARDWARE,
        VDS_FORCE_SOFTWARE
    };
    Q_ENUM(VideoDecoderSelection)

    // Mac only (for now)
    enum RendererSelection
    {
        RS_PROBE_ONLY = -1, // Only valid for probing decoder properties
        RS_AUTO,
        RS_VULKAN,
        RS_METAL,
        RS_AVSBDL
    };
    Q_ENUM(RendererSelection)

    enum WindowMode
    {
        WM_FULLSCREEN,
        WM_FULLSCREEN_DESKTOP,
        WM_WINDOWED
    };
    Q_ENUM(WindowMode)

    enum UIDisplayMode
    {
        UI_WINDOWED,
        UI_MAXIMIZED,
        UI_FULLSCREEN
    };
    Q_ENUM(UIDisplayMode)

    // New entries must go at the end of the enum
    // to avoid renumbering existing entries (which
    // would affect existing user preferences).
    enum Language
    {
        LANG_AUTO,
        LANG_EN,
        LANG_FR,
        LANG_ZH_CN,
        LANG_DE,
        LANG_NB_NO,
        LANG_RU,
        LANG_ES,
        LANG_JA,
        LANG_VI,
        LANG_TH,
        LANG_KO,
        LANG_HU,
        LANG_NL,
        LANG_SV,
        LANG_TR,
        LANG_UK,
        LANG_ZH_TW,
        LANG_PT,
        LANG_PT_BR,
        LANG_EL,
        LANG_IT,
        LANG_HI,
        LANG_PL,
        LANG_CS,
        LANG_HE,
        LANG_CKB,
        LANG_LT,
        LANG_ET,
        LANG_BG,
        LANG_EO,
        LANG_TA,
    };
    Q_ENUM(Language);

    enum CaptureSysKeysMode
    {
        CSK_OFF,
        CSK_FULLSCREEN,
        CSK_ALWAYS,
    };
    Q_ENUM(CaptureSysKeysMode);

    enum MacModifierKey
    {
        MMK_CONTROL,
        MMK_OPTION,
        MMK_SHIFT,
        MMK_COMMAND,
        MMK_FN,
    };
    Q_ENUM(MacModifierKey);

    enum KeyboardShortcutModifier
    {
        KSM_SHIFT = 0x01,
        KSM_CTRL = 0x02,
        KSM_ALT = 0x04,
        KSM_META = 0x08,
    };
    Q_ENUM(KeyboardShortcutModifier);
    enum FramePacingMode
    {
        FRAME_PACING_IMMEDIATE = 0,
        FRAME_PACING_DISPLAY_LOCKED = 1,
    };
    Q_ENUM(FramePacingMode)

    enum PresentMode
    {
        PRESENT_AUTO = 0,
        PRESENT_FIXED = 1,
        PRESENT_VRR = 2,
        PRESENT_NO_VSYNC = 3,
    };
    Q_ENUM(PresentMode)

    Q_PROPERTY(int width MEMBER width NOTIFY displayModeChanged)
    Q_PROPERTY(int height MEMBER height NOTIFY displayModeChanged)
    Q_PROPERTY(int fps MEMBER fps NOTIFY displayModeChanged)
    Q_PROPERTY(int bitrateKbps MEMBER bitrateKbps NOTIFY bitrateChanged)
    Q_PROPERTY(bool unlockBitrate MEMBER unlockBitrate NOTIFY unlockBitrateChanged)
    Q_PROPERTY(bool autoAdjustBitrate MEMBER autoAdjustBitrate NOTIFY autoAdjustBitrateChanged)
    Q_PROPERTY(bool enableVsync MEMBER enableVsync NOTIFY enableVsyncChanged)
    Q_PROPERTY(bool gameOptimizations MEMBER gameOptimizations NOTIFY gameOptimizationsChanged)
    Q_PROPERTY(bool playAudioOnHost MEMBER playAudioOnHost NOTIFY playAudioOnHostChanged)
    Q_PROPERTY(bool streamMicToHost MEMBER streamMicToHost NOTIFY streamMicToHostChanged)
    Q_PROPERTY(QString micCaptureDevice MEMBER micCaptureDevice NOTIFY micCaptureDeviceChanged)
    Q_PROPERTY(bool multiController MEMBER multiController NOTIFY multiControllerChanged)
    Q_PROPERTY(bool enableMdns MEMBER enableMdns NOTIFY enableMdnsChanged)
    Q_PROPERTY(bool quitAppAfter MEMBER quitAppAfter NOTIFY quitAppAfterChanged)
    Q_PROPERTY(bool absoluteMouseMode MEMBER absoluteMouseMode NOTIFY absoluteMouseModeChanged)
    Q_PROPERTY(bool absoluteTouchMode MEMBER absoluteTouchMode NOTIFY absoluteTouchModeChanged)
    Q_PROPERTY(bool framePacing MEMBER framePacing NOTIFY framePacingChanged)
    Q_PROPERTY(bool connectionWarnings MEMBER connectionWarnings NOTIFY connectionWarningsChanged)
    Q_PROPERTY(bool configurationWarnings MEMBER configurationWarnings NOTIFY configurationWarningsChanged)
    Q_PROPERTY(bool richPresence MEMBER richPresence NOTIFY richPresenceChanged)
    Q_PROPERTY(bool gamepadMouse MEMBER gamepadMouse NOTIFY gamepadMouseChanged)
    Q_PROPERTY(bool detectNetworkBlocking MEMBER detectNetworkBlocking NOTIFY detectNetworkBlockingChanged)
    Q_PROPERTY(bool showPerformanceOverlay MEMBER showPerformanceOverlay NOTIFY showPerformanceOverlayChanged)
    Q_PROPERTY(AudioConfig audioConfig MEMBER audioConfig NOTIFY audioConfigChanged)
    Q_PROPERTY(SpatialAudioConfig spatialAudioConfig MEMBER spatialAudioConfig NOTIFY spatialAudioConfigChanged)
    Q_PROPERTY(VideoCodecConfig videoCodecConfig MEMBER videoCodecConfig NOTIFY videoCodecConfigChanged)
    Q_PROPERTY(bool enableHdr MEMBER enableHdr NOTIFY enableHdrChanged)
    Q_PROPERTY(bool enableYUV444 MEMBER enableYUV444 NOTIFY enableYUV444Changed)
    Q_PROPERTY(VideoDecoderSelection videoDecoderSelection MEMBER videoDecoderSelection NOTIFY videoDecoderSelectionChanged)
    Q_PROPERTY(RendererSelection rendererSelection MEMBER rendererSelection NOTIFY rendererSelectionChanged)
    Q_PROPERTY(WindowMode windowMode MEMBER windowMode NOTIFY windowModeChanged)
    Q_PROPERTY(WindowMode recommendedFullScreenMode MEMBER recommendedFullScreenMode CONSTANT)
    Q_PROPERTY(UIDisplayMode uiDisplayMode MEMBER uiDisplayMode NOTIFY uiDisplayModeChanged)
    Q_PROPERTY(bool swapMouseButtons MEMBER swapMouseButtons NOTIFY mouseButtonsChanged)
    Q_PROPERTY(bool muteOnFocusLoss MEMBER muteOnFocusLoss NOTIFY muteOnFocusLossChanged)
    Q_PROPERTY(bool backgroundGamepad MEMBER backgroundGamepad NOTIFY backgroundGamepadChanged)
    Q_PROPERTY(bool reverseScrollDirection MEMBER reverseScrollDirection NOTIFY reverseScrollDirectionChanged)
    Q_PROPERTY(bool swapFaceButtons MEMBER swapFaceButtons NOTIFY swapFaceButtonsChanged)
    Q_PROPERTY(bool keepAwake MEMBER keepAwake NOTIFY keepAwakeChanged)
    Q_PROPERTY(bool suppressAwdl MEMBER suppressAwdl NOTIFY suppressAwdlChanged)
    Q_PROPERTY(int audioPlaybackThresholdMs MEMBER audioPlaybackThresholdMs NOTIFY audioPlaybackThresholdMsChanged)
    Q_PROPERTY(int audioDropThresholdMs MEMBER audioDropThresholdMs NOTIFY audioDropThresholdMsChanged)
    Q_PROPERTY(CaptureSysKeysMode captureSysKeysMode MEMBER captureSysKeysMode NOTIFY captureSysKeysModeChanged)
    Q_PROPERTY(Language language MEMBER language NOTIFY languageChanged);
    Q_PROPERTY(MacModifierKey macCtrlMapping MEMBER macCtrlMapping NOTIFY macModifierMappingChanged)
    Q_PROPERTY(MacModifierKey macAltMapping MEMBER macAltMapping NOTIFY macModifierMappingChanged)
    Q_PROPERTY(MacModifierKey macShiftMapping MEMBER macShiftMapping NOTIFY macModifierMappingChanged)
    Q_PROPERTY(MacModifierKey macMetaMapping MEMBER macMetaMapping NOTIFY macModifierMappingChanged)
    Q_PROPERTY(bool macUseFKeysForStreaming MEMBER macUseFKeysForStreaming NOTIFY macUseFKeysForStreamingChanged)
    Q_PROPERTY(bool disableCtrlEscStartMenu MEMBER disableCtrlEscStartMenu NOTIFY ctrlEscBehaviorChanged)
    Q_PROPERTY(QString activeStreamQuitShortcutKey MEMBER activeStreamQuitShortcutKey NOTIFY activeStreamQuitShortcutChanged)
    Q_PROPERTY(int activeStreamQuitShortcutModifiers MEMBER activeStreamQuitShortcutModifiers NOTIFY activeStreamQuitShortcutChanged)
    Q_PROPERTY(AudioRenderer audioRenderer MEMBER audioRenderer NOTIFY audioRendererChanged)
    Q_PROPERTY(FramePacingMode framePacingMode MEMBER framePacingMode NOTIFY framePacingModeChanged)
    Q_PROPERTY(PresentMode presentMode MEMBER presentMode NOTIFY presentModeChanged)
    Q_PROPERTY(bool showPerformanceGraphs MEMBER showPerformanceGraphs NOTIFY showPerformanceGraphsChanged)
    Q_PROPERTY(int vtMetalFramesInFlight MEMBER vtMetalFramesInFlight NOTIFY vtMetalFramesInFlightChanged)
    Q_PROPERTY(bool metalNativeFullscreen MEMBER metalNativeFullscreen NOTIFY metalNativeFullscreenChanged)
    Q_PROPERTY(bool metalEarliestPresent MEMBER metalEarliestPresent NOTIFY metalEarliestPresentChanged)
    Q_PROPERTY(bool metalPerformanceHud MEMBER metalPerformanceHud NOTIFY metalPerformanceHudChanged)

    Q_INVOKABLE bool retranslate();
    Q_INVOKABLE QString getActiveStreamQuitShortcutText() const;
    Q_INVOKABLE void resetActiveStreamQuitShortcut();

    // Directly accessible members for preferences
    int width;
    int height;
    int fps;
    int bitrateKbps;
    bool unlockBitrate;
    bool autoAdjustBitrate;
    bool enableVsync;
    bool gameOptimizations;
    bool playAudioOnHost;
    bool streamMicToHost;
    QString micCaptureDevice;
    bool multiController;
    bool enableMdns;
    bool quitAppAfter;
    bool absoluteMouseMode;
    bool absoluteTouchMode;
    bool framePacing;
    bool connectionWarnings;
    bool configurationWarnings;
    bool richPresence;
    bool gamepadMouse;
    bool detectNetworkBlocking;
    bool showPerformanceOverlay;
    bool swapMouseButtons;
    bool muteOnFocusLoss;
    bool backgroundGamepad;
    bool reverseScrollDirection;
    bool swapFaceButtons;
    bool keepAwake;
    bool suppressAwdl;
    int audioPlaybackThresholdMs;
    int audioDropThresholdMs;
    int packetSize;
    AudioConfig audioConfig;
    SpatialAudioConfig spatialAudioConfig;
    VideoCodecConfig videoCodecConfig;
    bool enableHdr;
    bool enableYUV444;
    VideoDecoderSelection videoDecoderSelection;
    WindowMode windowMode;
    WindowMode recommendedFullScreenMode;
    UIDisplayMode uiDisplayMode;
    Language language;
    CaptureSysKeysMode captureSysKeysMode;
    MacModifierKey macCtrlMapping;
    MacModifierKey macAltMapping;
    MacModifierKey macShiftMapping;
    MacModifierKey macMetaMapping;
    bool macUseFKeysForStreaming;
    bool disableCtrlEscStartMenu;
    QString activeStreamQuitShortcutKey;
    int activeStreamQuitShortcutModifiers;
    RendererSelection rendererSelection;
    AudioRenderer audioRenderer;
    FramePacingMode framePacingMode;
    PresentMode presentMode;
    bool showPerformanceGraphs;
    int vtMetalFramesInFlight;
    bool metalNativeFullscreen;
    bool metalEarliestPresent;
    static constexpr const char* MetalHudKey = "metalPerformanceHud";
    bool metalPerformanceHud;

signals:
    void displayModeChanged();
    void bitrateChanged();
    void unlockBitrateChanged();
    void autoAdjustBitrateChanged();
    void enableVsyncChanged();
    void gameOptimizationsChanged();
    void playAudioOnHostChanged();
    void streamMicToHostChanged();
    void micCaptureDeviceChanged();
    void multiControllerChanged();
    void unsupportedFpsChanged();
    void enableMdnsChanged();
    void quitAppAfterChanged();
    void absoluteMouseModeChanged();
    void absoluteTouchModeChanged();
    void audioConfigChanged();
    void spatialAudioConfigChanged();
    void videoCodecConfigChanged();
    void enableHdrChanged();
    void enableYUV444Changed();
    void videoDecoderSelectionChanged();
    void uiDisplayModeChanged();
    void windowModeChanged();
    void framePacingChanged();
    void connectionWarningsChanged();
    void configurationWarningsChanged();
    void richPresenceChanged();
    void gamepadMouseChanged();
    void detectNetworkBlockingChanged();
    void showPerformanceOverlayChanged();
    void mouseButtonsChanged();
    void muteOnFocusLossChanged();
    void backgroundGamepadChanged();
    void reverseScrollDirectionChanged();
    void swapFaceButtonsChanged();
    void captureSysKeysModeChanged();
    void keepAwakeChanged();
    void suppressAwdlChanged();
    void audioPlaybackThresholdMsChanged();
    void audioDropThresholdMsChanged();
    void languageChanged();
    void macModifierMappingChanged();
    void macUseFKeysForStreamingChanged();
    void ctrlEscBehaviorChanged();
    void activeStreamQuitShortcutChanged();
    void rendererSelectionChanged();
    void audioRendererChanged();
    void framePacingModeChanged();
    void presentModeChanged();
    void showPerformanceGraphsChanged();
    void vtMetalFramesInFlightChanged();
    void metalNativeFullscreenChanged();
    void metalEarliestPresentChanged();
    void metalPerformanceHudChanged();

private:
    explicit StreamingPreferences(QQmlEngine *qmlEngine);

    QString getSuffixFromLanguage(Language lang);

    QQmlEngine* m_QmlEngine;
};

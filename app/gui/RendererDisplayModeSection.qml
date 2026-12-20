import QtQuick 2.9
import QtQuick.Controls 2.2
import QtQuick.Layouts 1.2

import StreamingPreferences 1.0
import SystemProperties 1.0

Column {
    id: root
    width: parent ? parent.width : 400
    spacing: 8

    property var languageChangedSignal
    readonly property bool canUseMetal: SystemProperties.isDarwin &&
                                        (StreamingPreferences.rendererSelection === StreamingPreferences.RS_METAL ||
                                         StreamingPreferences.rendererSelection === StreamingPreferences.RS_AUTO)

    visible: SystemProperties.hasDesktopEnvironment

    function reinitializeWindowMode() {
        if (!windowModeComboBox.visible) {
            return
        }

        windowModeComboBox.model = windowModeComboBox.createModel()
        windowModeComboBox.currentIndex = 0

        var savedWm = StreamingPreferences.windowMode
        for (var i = 0; i < windowModeComboBox.model.count; i++) {
            var thisWm = windowModeComboBox.model.get(i).val
            if (savedWm === thisWm) {
                windowModeComboBox.currentIndex = i
                break
            }
        }

        windowModeComboBox.activated(windowModeComboBox.currentIndex)
    }

    GridLayout {
        id: grid
        width: parent.width
        columns: 2
        columnSpacing: 10
        rowSpacing: 8

        Label {
            visible: SystemProperties.isDarwin
            text: qsTr("Renderer")
            font.pointSize: 12
            wrapMode: Text.Wrap
            Layout.fillWidth: true
        }

        Label {
            visible: SystemProperties.isDarwin
            text: qsTr("Renderer options")
            font.pointSize: 12
            wrapMode: Text.Wrap
            Layout.fillWidth: true
        }

        AutoResizingComboBox {
            Layout.fillWidth: true
            // ignore setting the index at first, and actually set it when the component is loaded
            Component.onCompleted: {
                var saved_rs = StreamingPreferences.rendererSelection

                // Default to Automatic
                currentIndex = 0

                for(var i = 0; i < rendererListModel.count; i++) {
                    var el_rs = rendererListModel.get(i).val;
                    if (saved_rs === el_rs) {
                        currentIndex = i
                        break
                    }
                }

                activated(currentIndex)
            }

            id: rendererComboBox
            visible: SystemProperties.isDarwin
            textRole: "text"
            model: ListModel {
                id: rendererListModel
                ListElement {
                    text: qsTr("Automatic (Recommended)")
                    val: StreamingPreferences.RS_AUTO
                }
                ListElement {
                    text: "Vulkan"
                    val: StreamingPreferences.RS_VULKAN
                }
                ListElement {
                    text: "Metal"
                    val: StreamingPreferences.RS_METAL
                }
                ListElement {
                    text: "AVSampleBufferDisplayLayer"
                    val: StreamingPreferences.RS_AVSBDL
                }
            }
            // ::onActivated must be used, as it only listens for when the index is changed by a human
            onActivated : {
                StreamingPreferences.rendererSelection = rendererListModel.get(currentIndex).val
            }
        }

        AutoResizingComboBox {
            id: rendererOptionsComboBoxMac
            Layout.fillWidth: true
            textRole: "text"
            visible: Qt.platform.os === "osx"
            enabled: Qt.platform.os === "osx" && StreamingPreferences.rendererSelection === StreamingPreferences.RS_METAL

            model: ListModel {
                id: rendererOptionsListModel

                ListElement {
                    text: qsTr("Frames in flight: 3 (recommended)")
                    val: 3
                }

                ListElement {
                    text: qsTr("Frames in flight: 2")
                    val: 2
                }
            }

            Component.onCompleted: {
                if (!visible) {
                    return
                }

                currentIndex = 0
                for (var i = 0; i < rendererOptionsListModel.count; i++) {
                    if (StreamingPreferences.vtMetalFramesInFlight === rendererOptionsListModel.get(i).val) {
                        currentIndex = i
                        break
                    }
                }

                activated(currentIndex)
            }

            onActivated: {
                StreamingPreferences.vtMetalFramesInFlight = rendererOptionsListModel.get(currentIndex).val
            }

            ToolTip.delay: 1000
            ToolTip.timeout: -1
            ToolTip.visible: hovered
            ToolTip.text: qsTr("Use 2 frames for lower latency. 3 frames may be needed for higher framerates.")
        }

        Label {
            text: qsTr("Display mode")
            font.pointSize: 12
            wrapMode: Text.Wrap
            Layout.fillWidth: true
        }

        Label {
            text: qsTr("Frame pacing mode")
            font.pointSize: 12
            wrapMode: Text.Wrap
            Layout.fillWidth: true
        }

        AutoResizingComboBox {
            id: windowModeComboBox
            Layout.fillWidth: true
            enabled: !SystemProperties.rendererAlwaysFullScreen
            visible: SystemProperties.hasDesktopEnvironment
            hoverEnabled: true
            textRole: "text"

            function createModel() {
                var model = Qt.createQmlObject('import QtQuick 2.0; ListModel {}', root, '')

                if (Qt.platform.os !== "osx") {
                    model.append({
                        text: qsTr("Fullscreen"),
                        val: StreamingPreferences.WM_FULLSCREEN
                    })
                }

                model.append({
                    text: qsTr("Borderless windowed"),
                    val: StreamingPreferences.WM_FULLSCREEN_DESKTOP
                })

                model.append({
                    text: qsTr("Windowed"),
                    val: StreamingPreferences.WM_WINDOWED
                })

                for (var i = 0; i < model.count; i++) {
                    var thisWm = model.get(i).val
                    if (thisWm === StreamingPreferences.recommendedFullScreenMode) {
                        model.get(i).text += " " + qsTr("(Recommended)")
                        model.move(i, 0, 1)
                        break
                    }
                }

                return model
            }

            Component.onCompleted: {
                reinitializeWindowMode()

                if (languageChangedSignal) {
                    languageChangedSignal.connect(reinitializeWindowMode)
                }
            }

            onActivated: {
                StreamingPreferences.windowMode = model.get(currentIndex).val
            }

            ToolTip.delay: 1000
            ToolTip.timeout: -1
            ToolTip.visible: hovered
            ToolTip.text: Qt.platform.os === "osx"
                ? qsTr("Borderless windowed generally provides the best performance. When used with an external VRR display, VRR will be enabled automatically.")
                : qsTr("Fullscreen generally provides the best performance, but borderless windowed may work better with features like Alt+Tab, screenshot tools, and overlays.")
        }

        AutoResizingComboBox {
            id: framePacingComboBox
            Layout.fillWidth: true
            hoverEnabled: true
            textRole: "text"

            model: ListModel {
                id: framePacingListModel

                ListElement {
                    text: qsTr("Immediate (recommended)")
                    val: StreamingPreferences.FRAME_PACING_IMMEDIATE
                }

                ListElement {
                    text: qsTr("Display-locked")
                    val: StreamingPreferences.FRAME_PACING_DISPLAY_LOCKED
                }
            }

            Component.onCompleted: {
                currentIndex = 0
                for (var i = 0; i < framePacingListModel.count; i++) {
                    if (StreamingPreferences.framePacingMode === framePacingListModel.get(i).val) {
                        currentIndex = i
                        break
                    }
                }

                activated(currentIndex)
            }

            onActivated: {
                StreamingPreferences.framePacingMode = framePacingListModel.get(currentIndex).val
                StreamingPreferences.framePacing = StreamingPreferences.framePacingMode === StreamingPreferences.FRAME_PACING_DISPLAY_LOCKED
            }

            ToolTip.delay: 1000
            ToolTip.timeout: -1
            ToolTip.visible: hovered
            ToolTip.text:
                qsTr("Immediate: renders frames as they arrive, either with or without vsync. When the stream fps drops below max, stutters may occur.\n\n") +
                qsTr("Display-locked: renders at the client refresh rate and displays new or repeat frames according to the PTS timestamp. Best for: lower fps content, video, film.")
        }

        CheckBox {
            Layout.columnSpan: 2
            Layout.fillWidth: true
            text: qsTr("Enable V-sync")
            font.pointSize: 12
            checked: StreamingPreferences.enableVsync
            onToggled: {
                StreamingPreferences.enableVsync = checked
                StreamingPreferences.presentMode = checked ? StreamingPreferences.PRESENT_AUTO : StreamingPreferences.PRESENT_NO_VSYNC
            }
        }

        CheckBox {
            Layout.columnSpan: 2
            Layout.fillWidth: true
            visible: root.canUseMetal
            hoverEnabled: true
            text: qsTr("Limit fullscreen Metal rendering to native display resolution")
            font.pointSize: 12
            checked: StreamingPreferences.metalNativeFullscreen
            onToggled: StreamingPreferences.metalNativeFullscreen = checked
            ToolTip.delay: 750
            ToolTip.visible: hovered
            ToolTip.text: qsTr("Avoid rendering extra pixels when macOS scales a larger image down to the display. This keeps the stream resolution and desktop scaling unchanged.")
        }

        CheckBox {
            Layout.columnSpan: 2
            Layout.fillWidth: true
            visible: root.canUseMetal
            enabled: StreamingPreferences.enableVsync && StreamingPreferences.framePacingMode === StreamingPreferences.FRAME_PACING_IMMEDIATE
            hoverEnabled: true
            text: qsTr("Present at the earliest available refresh")
            font.pointSize: 12
            checked: StreamingPreferences.metalEarliestPresent
            onToggled: StreamingPreferences.metalEarliestPresent = checked
            ToolTip.delay: 750
            ToolTip.visible: hovered
            ToolTip.text: qsTr("With Immediate pacing and fixed V-sync, Metal presents the newest ready frame at the next available refresh. Older queued frames are skipped during bursts. Press Ctrl+Option+Shift+P during a stream to compare with scheduled presentation.")
        }

        CheckBox {
            Layout.columnSpan: 2
            Layout.fillWidth: true
            visible: root.canUseMetal
            hoverEnabled: true
            text: qsTr("Show Apple’s Metal performance HUD (restart required)")
            font.pointSize: 12
            checked: StreamingPreferences.metalPerformanceHud
            onToggled: StreamingPreferences.metalPerformanceHud = checked
            ToolTip.delay: 750
            ToolTip.visible: hovered
            ToolTip.text: qsTr("Quit and reopen Moonshine to apply this diagnostic setting. In fullscreen, check the layer size in the HUD to see whether macOS uses direct or composited presentation.")
        }

        CheckBox {
            id: performanceStatsCheck
            Layout.fillWidth: true
            hoverEnabled: true
            text: qsTr("Show performance stats")
            font.pointSize: 12
            checked: StreamingPreferences.showPerformanceOverlay

            onCheckedChanged: {
                StreamingPreferences.showPerformanceOverlay = checked
            }

            ToolTip.delay: 1000
            ToolTip.timeout: -1
            ToolTip.visible: hovered
            ToolTip.text:
                qsTr("Display real-time stream performance information while streaming.") + "\n\n" +
                qsTr("You can toggle it at any time while streaming using Ctrl+Alt+Shift+S or Select+L1+R1+X.") + "\n\n" +
                qsTr("The performance overlay is not supported on Steam Link or Raspberry Pi.")
        }

        CheckBox {
            id: performanceGraphsCheck
            Layout.fillWidth: true
            hoverEnabled: true
            text: qsTr("Show performance graphs")
            font.pointSize: 12
            checked: StreamingPreferences.showPerformanceGraphs

            onCheckedChanged: {
                StreamingPreferences.showPerformanceGraphs = checked
            }

            ToolTip.delay: 1000
            ToolTip.timeout: -1
            ToolTip.visible: hovered
            ToolTip.text: qsTr(
                "Track frame timing, dropped frames, queue depth, bitrate and delay trend. A sustained positive trend means frames are arriving progressively later. Click a graph to enlarge it.")
        }

        Label {
            Layout.columnSpan: 2
            Layout.fillWidth: true
            id: bitrateDesc
            visible: root.canUseMetal
            text: qsTr("With Metal, use Ctrl+Option+Shift+G to toggle graphs and Ctrl+Option+Shift+S to toggle stats during a stream.")
            font.pointSize: 12
            wrapMode: Text.WordWrap
        }

        CheckBox {
            id: enableHdr
            width: parent.width
            text: qsTr("Enable HDR")
            font.pointSize: 12

            enabled: SystemProperties.supportsHdr
            checked: enabled && StreamingPreferences.enableHdr
            onCheckedChanged: {
                StreamingPreferences.enableHdr = checked
            }

            // Updating StreamingPreferences.videoCodecConfig is handled above

            ToolTip.delay: 1000
            ToolTip.timeout: 5000
            ToolTip.visible: hovered
            ToolTip.text: enabled ?
                                qsTr("The stream will be HDR-capable, but some games may require an HDR monitor on your host PC to enable HDR mode.")
                            :
                                qsTr("HDR streaming is not supported on this PC.")
        }
    }
}

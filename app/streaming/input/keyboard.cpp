#include "streaming/session.h"

#if defined(Q_OS_DARWIN) && defined(HAVE_FFMPEG) && !defined(IMGUI_DISABLE)
#include "imgui/devui.h"
#endif

#include <Limelight.h>
#include "SDL_compat.h"

#define VK_0 0x30
#define VK_A 0x41

// These are real Windows VK_* codes
#ifndef VK_F1
#define VK_F1 0x70
#define VK_F13 0x7C
#define VK_NUMPAD0 0x60
#endif

#define MAKE_KEYPRESS_STATE(code, modifiers, flags) \
    ((uint32_t)(uint16_t)(code) | \
    ((uint32_t)(uint8_t)((modifiers) & MODIFIER_EXTENDED) << 16) | \
    ((uint32_t)(uint8_t)(flags) << 24))

#define GET_KEYPRESS_CODE(x) ((short)((x) & 0xFFFF))
#define GET_KEYPRESS_EXTENDED_MODIFIER(x) ((char)(((x) >> 16) & 0xFF))
#define GET_KEYPRESS_FLAGS(x) ((char)(((x) >> 24) & 0xFF))

#ifdef Q_OS_DARWIN
static bool isMacPhysicalModifierActive(SDL_Keymod mods, StreamingPreferences::MacModifierKey key)
{
    switch (key) {
    case StreamingPreferences::MMK_CONTROL:
        return (mods & KMOD_CTRL) != 0;
    case StreamingPreferences::MMK_OPTION:
        return (mods & KMOD_ALT) != 0;
    case StreamingPreferences::MMK_SHIFT:
        return (mods & KMOD_SHIFT) != 0;
    case StreamingPreferences::MMK_COMMAND:
        return (mods & KMOD_GUI) != 0;
    case StreamingPreferences::MMK_FN:
        return (mods & KMOD_MODE) != 0;
    }

    return false;
}

static bool getMacPhysicalModifierForScancode(SDL_Scancode scancode,
                                              StreamingPreferences::MacModifierKey* physicalKey,
                                              bool* isLeft)
{
    switch (scancode) {
    case SDL_SCANCODE_LCTRL:
    case SDL_SCANCODE_RCTRL:
        *physicalKey = StreamingPreferences::MMK_CONTROL;
        break;
    case SDL_SCANCODE_LALT:
    case SDL_SCANCODE_RALT:
        *physicalKey = StreamingPreferences::MMK_OPTION;
        break;
    case SDL_SCANCODE_LSHIFT:
    case SDL_SCANCODE_RSHIFT:
        *physicalKey = StreamingPreferences::MMK_SHIFT;
        break;
    case SDL_SCANCODE_LGUI:
    case SDL_SCANCODE_RGUI:
        *physicalKey = StreamingPreferences::MMK_COMMAND;
        break;
    case SDL_SCANCODE_MODE:
        *physicalKey = StreamingPreferences::MMK_FN;
        break;
    default:
        return false;
    }

    *isLeft = scancode == SDL_SCANCODE_LSHIFT ||
              scancode == SDL_SCANCODE_LCTRL ||
              scancode == SDL_SCANCODE_LALT ||
              scancode == SDL_SCANCODE_LGUI ||
              scancode == SDL_SCANCODE_MODE;
    return true;
}

static bool macPhysicalModifierRequiresSystemKeyCapture(StreamingPreferences::MacModifierKey key)
{
    return key == StreamingPreferences::MMK_COMMAND;
}
#endif

void SdlInputHandler::performKeyboardShortcut(SdlKeyboardListener::Shortcut shortcut)
{
    switch (shortcut) {
    case SdlKeyboardListener::ShortcutQuitActiveStream:
        SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                    "Detected quit key combo");

        // Push a quit event to the main loop
        SDL_Event event;
        event.type = SDL_QUIT;
        event.quit.timestamp = SDL_GetTicks();
        SDL_PushEvent(&event);
        break;

    case SdlKeyboardListener::ShortcutUngrabInput:
        SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                    "Detected mouse capture toggle combo");

        // Stop handling future input
        setCaptureActive(!isCaptureActive());

        // Force raise all keys to ensure they aren't stuck,
        // since we won't get their key up events.
        raiseAllKeys();
        break;

    case SdlKeyboardListener::ShortcutToggleFullScreen:
        SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                    "Detected full-screen toggle combo");
        Session::s_ActiveSession->toggleFullscreen();

        // Force raise all keys just be safe across this full-screen/windowed
        // transition just in case key events get lost.
        raiseAllKeys();
        break;

    case SdlKeyboardListener::ShortcutToggleStatsOverlay:
        SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                    "Detected stats toggle combo");

        // Toggle the stats overlay
        Session::get()->getOverlayManager().setOverlayState(Overlay::OverlayDebug,
                                                            !Session::get()->getOverlayManager().isOverlayEnabled(Overlay::OverlayDebug));
        break;

#if defined(Q_OS_DARWIN) && defined(HAVE_FFMPEG) && !defined(IMGUI_DISABLE)
    case SdlKeyboardListener::ShortcutToggleEarliestPresent:
        DevUISettings::instance().SetConfig([](DevUIConfig& config) {
            config.earliestPresent = !config.earliestPresent;
        });
        break;
    case SdlKeyboardListener::ShortcutToggleGraphs: {
        const bool show = !Stats::instance().GetShowGraphs();
        Stats::instance().SetShowGraphs(show);
        DevUISettings::instance().SetConfig([show](DevUIConfig& config) {
            config.showGraphs = show;
        });
        break;
    }
#endif

    case SdlKeyboardListener::ShortcutToggleMouseMode:
        SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                    "Detected seamless mouse mode toggle combo");

        // Uncapture input
        setCaptureActive(false);

        // Toggle between captured relative input for games and seamless absolute
        // input for desktop use. Full-screen normally enables a separate pointer
        // region lock, so explicitly disable it in absolute mode to allow the
        // cursor to move onto another local display. Relative mouse mode captures
        // the cursor itself, but keeping the region lock enabled preserves the
        // expected captured state if relative mode is unavailable on the platform.
        m_AbsoluteMouseMode = !m_AbsoluteMouseMode;
        m_PointerRegionLockActive = !m_AbsoluteMouseMode;
        m_PointerRegionLockToggledByUser = true;

        // Recapture input
        setCaptureActive(true);
        break;

    case SdlKeyboardListener::ShortcutToggleCursorHide:
        SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                    "Detected show mouse combo");

        if (!SDL_GetRelativeMouseMode()) {
            m_MouseCursorCapturedVisibilityState = !m_MouseCursorCapturedVisibilityState;
            SDL_ShowCursor(m_MouseCursorCapturedVisibilityState);
        }
        else {
            SDL_LogWarn(SDL_LOG_CATEGORY_APPLICATION,
                        "Cursor can only be shown in remote desktop mouse mode");
        }
        break;

    case SdlKeyboardListener::ShortcutToggleMinimize:
        SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                    "Detected minimize combo");
        SDL_MinimizeWindow(m_Window);
        break;

    case SdlKeyboardListener::ShortcutPasteText:
    {
        SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                    "Detected type clipboard text combo");

        // Force raise all keys to ensure that none of them interfere
        // with the text we're going to type.
        raiseAllKeys();

        char* text;
        if (SDL_HasClipboardText() && (text = SDL_GetClipboardText()) != nullptr) {
            // Sending both CR and LF will lead to two newlines in the destination for
            // each newline in the source, so we fix up any CRLFs into just a single LF.
            for (char* c = text; *c != 0; c++) {
                if (*c == '\r' && *(c + 1) == '\n') {
                    // We're using strlen() rather than strlen() - 1 since we need to add 1
                    // to copy the null terminator which is not included in strlen()'s count.
                    memmove(c, c + 1, strlen(c));
                }
            }

            // Send this text to the PC
            LiSendUtf8TextEvent(text, (unsigned int)strlen(text));

            // SDL_GetClipboardText() allocates, so we must free
            SDL_free((void*)text);
        }
        else {
            SDL_LogWarn(SDL_LOG_CATEGORY_APPLICATION,
                        "No text in clipboard to paste!");
        }
        break;
    }

    case SdlKeyboardListener::ShortcutTogglePointerRegionLock:
        SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                    "Detected pointer region lock toggle combo");
        m_PointerRegionLockActive = !m_PointerRegionLockActive;

        // Remember that the user changed this manually, so we don't mess with it anymore
        // during windowed <-> full-screen transitions.
        m_PointerRegionLockToggledByUser = true;

        // Apply the new region lock
        updatePointerRegionLock();
        break;

    case SdlKeyboardListener::ShortcutQuitAndExitHostApp:
        SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                    "Detected quitAndExit key combo");

        // Indicate that we want to exit afterwards
        Session::get()->setShouldExit(true);

        // Push a quit event to the main loop
        SDL_Event quitExitEvent;
        quitExitEvent.type = SDL_QUIT;
        quitExitEvent.quit.timestamp = SDL_GetTicks();
        SDL_PushEvent(&quitExitEvent);
        break;

    case SdlKeyboardListener::ShortcutToggleKeyboardGrab:
        SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                    "Detected keyboard grab toggle combo");

        // Toggle the system key capture mode
        if (isSystemKeyCaptureActive()) {
            m_CaptureSystemKeysMode = StreamingPreferences::CSK_OFF;
        }
        else {
            m_CaptureSystemKeysMode = StreamingPreferences::CSK_ALWAYS;
        }

        updateKeyboardGrabState();
        break;

    case SdlKeyboardListener::ShortcutNone:
    default:
        Q_UNREACHABLE();
    }
}

void SdlInputHandler::handleKeyEvent(SDL_KeyboardEvent* event)
{
    short keyCode;
    char modifiers;
    char shortcutModifiers = 0;
    char flags;
    bool shouldNotConvertToScanCodeOnServer = false;

    if (event->repeat) {
        // Ignore repeat key down events
        SDL_assert(event->state == SDL_PRESSED);
        return;
    }

    // Moonlight shortcuts describe physical client keys, so they must not change
    // when the user remaps Mac modifiers for the remote host.
    if (event->keysym.mod & KMOD_CTRL) {
        shortcutModifiers |= MODIFIER_CTRL;
    }
    if (event->keysym.mod & KMOD_ALT) {
        shortcutModifiers |= MODIFIER_ALT;
    }
    if (event->keysym.mod & KMOD_SHIFT) {
        shortcutModifiers |= MODIFIER_SHIFT;
    }
    if (event->keysym.mod & KMOD_GUI) {
        shortcutModifiers |= MODIFIER_META;
    }

#ifdef Q_OS_DARWIN
    auto mappedMacModifierForPhysicalKey = [this](StreamingPreferences::MacModifierKey physicalKey) {
        if (m_MacMetaMapping == physicalKey) {
            return !macPhysicalModifierRequiresSystemKeyCapture(physicalKey) || isSystemKeyCaptureActive() ?
                        MODIFIER_META : 0;
        }
        if (m_MacCtrlMapping == physicalKey) {
            return MODIFIER_CTRL;
        }
        if (m_MacAltMapping == physicalKey) {
            return MODIFIER_ALT;
        }
        if (m_MacShiftMapping == physicalKey) {
            return MODIFIER_SHIFT;
        }

        return 0;
    };

    auto mappedMacModifiers = [mappedMacModifierForPhysicalKey](SDL_Keymod mods) {
        char mappedModifiers = 0;
        const StreamingPreferences::MacModifierKey physicalKeys[] = {
            StreamingPreferences::MMK_CONTROL,
            StreamingPreferences::MMK_OPTION,
            StreamingPreferences::MMK_SHIFT,
            StreamingPreferences::MMK_COMMAND,
            StreamingPreferences::MMK_FN,
        };

        for (StreamingPreferences::MacModifierKey physicalKey : physicalKeys) {
            if (isMacPhysicalModifierActive(mods, physicalKey)) {
                mappedModifiers |= mappedMacModifierForPhysicalKey(physicalKey);
            }
        }

        return mappedModifiers;
    };

    const char mappedModifiers = mappedMacModifiers(static_cast<SDL_Keymod>(event->keysym.mod));
#endif

    // Set modifier flags
    modifiers = 0;
#ifdef Q_OS_DARWIN
    modifiers = mappedModifiers;

    if (m_DisableCtrlEscStartMenu &&
        event->keysym.scancode == SDL_SCANCODE_ESCAPE &&
        (modifiers & MODIFIER_CTRL)) {
        return;
    }
#else
    if (event->keysym.mod & KMOD_CTRL) {
        modifiers |= MODIFIER_CTRL;
    }
    if (event->keysym.mod & KMOD_ALT) {
        modifiers |= MODIFIER_ALT;
    }
    if (event->keysym.mod & KMOD_SHIFT) {
        modifiers |= MODIFIER_SHIFT;
    }
    if (event->keysym.mod & KMOD_GUI) {
        if (isSystemKeyCaptureActive()) {
            modifiers |= MODIFIER_META;
        }
    }
#endif

    SdlKeyboardListener::Shortcut shortcut = m_KeyboardListener.matchKeyPress(event, shortcutModifiers);
    if (shortcut != SdlKeyboardListener::ShortcutNone) {
        performKeyboardShortcut(shortcut);
        return;
    }

    // Set keycode. We explicitly use scancode here because GFE will try to correct
    // for AZERTY layouts on the host but it depends on receiving VK_ values matching
    // a QWERTY layout to work.
    if (event->keysym.scancode >= SDL_SCANCODE_1 && event->keysym.scancode <= SDL_SCANCODE_9) {
        // SDL defines SDL_SCANCODE_0 > SDL_SCANCODE_9, so we need to handle that manually
        keyCode = (event->keysym.scancode - SDL_SCANCODE_1) + VK_0 + 1;
    }
    else if (event->keysym.scancode >= SDL_SCANCODE_A && event->keysym.scancode <= SDL_SCANCODE_Z) {
        keyCode = (event->keysym.scancode - SDL_SCANCODE_A) + VK_A;
    }
    else if (event->keysym.scancode >= SDL_SCANCODE_F1 && event->keysym.scancode <= SDL_SCANCODE_F12) {
        keyCode = (event->keysym.scancode - SDL_SCANCODE_F1) + VK_F1;
    }
    else if (event->keysym.scancode >= SDL_SCANCODE_F13 && event->keysym.scancode <= SDL_SCANCODE_F24) {
        keyCode = (event->keysym.scancode - SDL_SCANCODE_F13) + VK_F13;
    }
    else if (event->keysym.scancode >= SDL_SCANCODE_KP_1 && event->keysym.scancode <= SDL_SCANCODE_KP_9) {
        // SDL defines SDL_SCANCODE_KP_0 > SDL_SCANCODE_KP_9, so we need to handle that manually
        keyCode = (event->keysym.scancode - SDL_SCANCODE_KP_1) + VK_NUMPAD0 + 1;
    }
    else {
        switch (event->keysym.scancode) {
            case SDL_SCANCODE_BACKSPACE:
                keyCode = 0x08;
                break;
            case SDL_SCANCODE_TAB:
                keyCode = 0x09;
                break;
            case SDL_SCANCODE_CLEAR:
                keyCode = 0x0C;
                break;
            case SDL_SCANCODE_KP_ENTER:
                modifiers |= MODIFIER_EXTENDED;
                Q_FALLTHROUGH();
            case SDL_SCANCODE_RETURN:
                keyCode = 0x0D;
                break;
            case SDL_SCANCODE_PAUSE:
                keyCode = 0x13;
                break;
            case SDL_SCANCODE_CAPSLOCK:
                keyCode = 0x14;
                break;
            case SDL_SCANCODE_ESCAPE:
                keyCode = 0x1B;
                break;
            case SDL_SCANCODE_SPACE:
                keyCode = 0x20;
                break;
            case SDL_SCANCODE_PAGEUP:
                keyCode = 0x21;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_PAGEDOWN:
                keyCode = 0x22;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_END:
                keyCode = 0x23;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_HOME:
                keyCode = 0x24;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_LEFT:
                keyCode = 0x25;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_UP:
                keyCode = 0x26;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_RIGHT:
                keyCode = 0x27;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_DOWN:
                keyCode = 0x28;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_SELECT:
                keyCode = 0x29;
                break;
            case SDL_SCANCODE_EXECUTE:
                keyCode = 0x2B;
                break;
            case SDL_SCANCODE_PRINTSCREEN:
                keyCode = 0x2C;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_INSERT:
                keyCode = 0x2D;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_DELETE:
                keyCode = 0x2E;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_HELP:
                keyCode = 0x2F;
                break;
            case SDL_SCANCODE_KP_0:
                // See comment above about why we only handle SDL_SCANCODE_KP_0 here
                keyCode = VK_NUMPAD0;
                break;
            case SDL_SCANCODE_0:
                // See comment above about why we only handle SDL_SCANCODE_0 here
                keyCode = VK_0;
                break;
            case SDL_SCANCODE_KP_MULTIPLY:
                keyCode = 0x6A;
                break;
            case SDL_SCANCODE_KP_PLUS:
                keyCode = 0x6B;
                break;
            case SDL_SCANCODE_KP_COMMA:
                keyCode = 0x6C;
                break;
            case SDL_SCANCODE_KP_MINUS:
                keyCode = 0x6D;
                break;
            case SDL_SCANCODE_KP_PERIOD:
                keyCode = 0x6E;
                break;
            case SDL_SCANCODE_KP_DIVIDE:
                keyCode = 0x6F;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_NUMLOCKCLEAR:
                keyCode = 0x90;
                break;
            case SDL_SCANCODE_SCROLLLOCK:
                keyCode = 0x91;
                break;
#ifdef Q_OS_DARWIN
            case SDL_SCANCODE_LSHIFT:
            case SDL_SCANCODE_RSHIFT:
            case SDL_SCANCODE_LCTRL:
            case SDL_SCANCODE_RCTRL:
            case SDL_SCANCODE_LALT:
            case SDL_SCANCODE_RALT:
            case SDL_SCANCODE_LGUI:
            case SDL_SCANCODE_RGUI:
            case SDL_SCANCODE_MODE:
            {
                StreamingPreferences::MacModifierKey physicalKey;
                bool isLeft;
                if (!getMacPhysicalModifierForScancode(event->keysym.scancode, &physicalKey, &isLeft)) {
                    return;
                }

                if (m_MacMetaMapping == physicalKey) {
                    if (macPhysicalModifierRequiresSystemKeyCapture(physicalKey) && !isSystemKeyCaptureActive()) {
                        return;
                    }
                    keyCode = isLeft ? 0x5B : 0x5C;
                }
                else if (m_MacCtrlMapping == physicalKey) {
                    keyCode = isLeft ? 0xA2 : 0xA3;
                }
                else if (m_MacAltMapping == physicalKey) {
                    keyCode = isLeft ? 0xA4 : 0xA5;
                }
                else if (m_MacShiftMapping == physicalKey) {
                    keyCode = isLeft ? 0xA0 : 0xA1;
                }
                else {
                    return;
                }

                // Extended flags describe the remote key after mapping, not
                // the physical Mac key used to generate it.
                if (keyCode == 0x5B || keyCode == 0x5C || keyCode == 0xA3 || keyCode == 0xA5) {
                    modifiers |= MODIFIER_EXTENDED;
                }
                break;
            }
#else
            case SDL_SCANCODE_LSHIFT:
                keyCode = 0xA0;
                break;
            case SDL_SCANCODE_RSHIFT:
                keyCode = 0xA1;
                break;
            case SDL_SCANCODE_LCTRL:
                keyCode = 0xA2;
                break;
            case SDL_SCANCODE_RCTRL:
                keyCode = 0xA3;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_LALT:
                keyCode = 0xA4;
                break;
            case SDL_SCANCODE_RALT:
                keyCode = 0xA5;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_LGUI:
                if (!isSystemKeyCaptureActive()) {
                    return;
                }
                keyCode = 0x5B;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_RGUI:
                if (!isSystemKeyCaptureActive()) {
                    return;
                }
                keyCode = 0x5C;
                modifiers |= MODIFIER_EXTENDED;
                break;
#endif
            case SDL_SCANCODE_APPLICATION:
                keyCode = 0x5D;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_AC_BACK:
                keyCode = 0xA6;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_AC_FORWARD:
                keyCode = 0xA7;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_AC_REFRESH:
                keyCode = 0xA8;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_AC_STOP:
                keyCode = 0xA9;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_AC_SEARCH:
                keyCode = 0xAA;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_AC_BOOKMARKS:
                keyCode = 0xAB;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_AC_HOME:
                keyCode = 0xAC;
                modifiers |= MODIFIER_EXTENDED;
                break;
            case SDL_SCANCODE_SEMICOLON:
                keyCode = 0xBA;
                break;
            case SDL_SCANCODE_EQUALS:
                keyCode = 0xBB;
                break;
            case SDL_SCANCODE_COMMA:
                keyCode = 0xBC;
                break;
            case SDL_SCANCODE_MINUS:
                keyCode = 0xBD;
                break;
            case SDL_SCANCODE_PERIOD:
                keyCode = 0xBE;
                break;
            case SDL_SCANCODE_SLASH:
                keyCode = 0xBF;
                break;
            case SDL_SCANCODE_GRAVE:
                keyCode = 0xC0;
                break;
            case SDL_SCANCODE_LEFTBRACKET:
                keyCode = 0xDB;
                break;
            case SDL_SCANCODE_INTERNATIONAL3:
                shouldNotConvertToScanCodeOnServer = true;
                Q_FALLTHROUGH();
            case SDL_SCANCODE_BACKSLASH:
                keyCode = 0xDC;
                break;
            case SDL_SCANCODE_RIGHTBRACKET:
                keyCode = 0xDD;
                break;
            case SDL_SCANCODE_APOSTROPHE:
                keyCode = 0xDE;
                break;
            case SDL_SCANCODE_INTERNATIONAL1:
                shouldNotConvertToScanCodeOnServer = true;
                Q_FALLTHROUGH();
            case SDL_SCANCODE_NONUSBACKSLASH:
                keyCode = 0xE2;
                break;
            case SDL_SCANCODE_LANG1:
                keyCode = 0x1C;
                break;
            case SDL_SCANCODE_LANG2:
                keyCode = 0x1D;
                break;
            default:
                SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                            "Unhandled button event: %d",
                             event->keysym.scancode);
                return;
        }
    }

    keyCode |= 0x8000;
    flags = shouldNotConvertToScanCodeOnServer ? SS_KBE_FLAG_NON_NORMALIZED : 0;

    // Track the key state so we always know which keys are down
    if (event->state == SDL_PRESSED) {
        m_KeysDown.insert(MAKE_KEYPRESS_STATE(keyCode, modifiers, flags));
    }
    else {
        m_KeysDown.remove(MAKE_KEYPRESS_STATE(keyCode, modifiers, flags));
    }

    LiSendKeyboardEvent2(keyCode,
                         event->state == SDL_PRESSED ?
                             KEY_ACTION_DOWN : KEY_ACTION_UP,
                         modifiers,
                         flags);
}

void SdlInputHandler::raiseAllKeys()
{
    if (m_KeysDown.isEmpty()) {
        return;
    }

    SDL_LogInfo(SDL_LOG_CATEGORY_APPLICATION,
                "Raising %d keys",
                (int)m_KeysDown.count());

    for (auto keyDown : std::as_const(m_KeysDown)) {
        LiSendKeyboardEvent2(GET_KEYPRESS_CODE(keyDown),
                             KEY_ACTION_UP,
                             GET_KEYPRESS_EXTENDED_MODIFIER(keyDown),
                             GET_KEYPRESS_FLAGS(keyDown));
    }

    m_KeysDown.clear();
}

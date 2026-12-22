# Local Rewind project instructions

These instructions apply only to this project.

## Project context

- Local Rewind is a native Apple-silicon macOS app built with SwiftUI and AppKit.
- Microphone and system audio recordings and on-device transcription stay local.
- System audio uses Core Audio taps (macOS 14.2+) with System Audio Recording Only permission. Do not request screen/video capture access or enumerate screen windows. Browser page details use Automation.
- App startup and service wiring are in `app/Sources/LocalRecorder/main.swift`; app features are organized across `app/Sources/LocalRecorder/*.swift`.
- The runnable app is `Local Rewind.app` in this project directory.

## UI expectations

- Preserve native macOS menus and controls. The menu-bar dropdown uses AppKit's `NSMenu`; do not replace it with a custom popover that imitates a menu.
- While recording, show a red dot beside the menu-bar icon and an elapsed timer in the menu bar itself, not inside the dropdown.
- Keep the window icon beside the native menu's Open app action.
- Keep Settings available in the application menu and status-item menu. Permissions belongs in that separate Settings window, opened only on request, not automatically at launch or as a main-window tab.
- Show a clickable missing-permissions notice in the main window that opens Settings.
- Meeting rows must respond across their full content area, with the delete action independently clickable.

## Build and relaunch after changes

- After every completed app change, run `./app/build-app.sh` to build and sign the actual project app bundle. `swift build` alone does not update the app the user opens.
- After a successful build, terminate the running Local Rewind process from the terminal with `pkill -x LocalRecorder`, then reopen this project's bundle with `open "/Users/ala/Projects/LocalRecorder/Local Rewind.app"`. A missing process is normal and must not prevent launching. Do this yourself before handing the change back; do not routinely ask the user to quit and reopen it.
- The user has authorized this build, close, and relaunch workflow for this project. Request tool-level permissions if required by the environment.
- The user explicitly requests process termination without checking recording, transcription, or UI status first, even if it interrupts ongoing work. Do not inspect app state or use AppleScript to quit. Target only the exact `LocalRecorder` process name.
- Launch the explicit project bundle path above. No pre- or post-restart app-state checks are required. If the build fails, fix it before restarting.
- Documentation-only changes, including this file, do not require rebuilding or relaunching because they do not change the running app.
- Distinguish compilation checks from visual or interaction verification. Do not claim a UI fix was visually verified unless it was actually inspected.

# Local Rewind

Local Rewind is a native, Apple-silicon-only macOS menu-bar voice recorder.

## License

Local Rewind's original code and documentation are licensed under the
[PolyForm Noncommercial License 1.0.0](LICENSE).
You may inspect, build, use, modify, and share the software for purposes permitted
by that license, including personal noncommercial use. Commercial use requires
separate permission from AlaFalaki (https://github.com/AlaFalaki).
The license also permits use by the charitable, educational, public research,
public safety or health, environmental protection, and government organizations
specified in its terms. See LICENSE for the full terms.
This is source-available software, not an OSI-approved open-source license.

Third-party components retain their own licenses; existing notices are in
[ThirdPartyLicenses](ThirdPartyLicenses/). The project license does not replace
those terms.

## Current behavior

- Lives in the menu bar as a lightweight accessory app.
- Watches the frontmost application for common meeting/chat clients.
- Prompts to record after about four minutes in a dedicated meeting app, one minute on a recognized browser meeting page, ten seconds in a Slack huddle, or 30 seconds after a calendar meeting starts. A prompt is remembered for the same detected session across app relaunches.
- Records the microphone and system/meeting audio as separate local `.m4a` tracks and keeps a local meeting list.
- Clicking a meeting opens a detail view where Apple’s on-device `SpeechTranscriber` can transcribe the microphone and system tracks separately as “You” and “Meeting.”
- The main window includes Pause/Resume to temporarily stop saving both sources when you mute or need a private aside.
- Provides stop, playback/open, reveal-in-Finder, and delete actions.
- Does not upload recordings.
- The meeting assistant can use Apple’s on-device model or `mlx-community/Qwen3-4B-4bit`, downloaded on first use and run locally through MLX. Choose the provider under Settings → Assistant. The default context budget is 32K tokens (`MeetingModelConfiguration.defaultContextWindow`).
- Model generation calls share a first-in, first-out queue across both providers, including streaming responses. Only one call runs at a time. A failed call gets three retries after its initial attempt, then reports its error and releases the queue for the next call. Cancelled calls are not retried.
- After a recording is saved, processing runs transcription → summary → timeline even when the meeting page is closed. Meetings wait their turn, and the page shows each step’s queue, processing, retry, completion, or failure status. Failed steps have a manual Retry button. A transcription failure blocks later steps; a summary failure still allows the timeline to run.
- Opening a meeting selects its saved summary, otherwise its saved timeline, otherwise its transcript.
- Settings → Export & Import transfers audio, transcripts, and basic meeting details in `.lrew` files. These are not full library backups: summaries, notes, project organization, and question history are excluded. Keep the original library to preserve that work.

## Build and run

### Repository layout

- `app/` contains the Swift package, tests, assets, and bundle build script.
- `stressTester/` contains the optional Stress Tester companion package in local checkouts that have it.

### Code map

- `app/Sources/LocalRecorder/main.swift` starts the app, builds native menus and windows, wires services into `RecorderModel`, and sets the storage roots.
- `MeetingDetectionService.swift` and `BrowserMeetingDetectionService.swift` detect meetings and apply reminder policy; `MeetingReminderPolicy` is in `main.swift`.
- `RecordingLifecycleService.swift`, `AudioRecordingService.swift`, `MicrophoneAudioCapture.swift`, and `SystemAudioCapture.swift` own capture and saved audio. A saved recording starts `MeetingProcessingService`, which coordinates transcription, summary, timeline, retry, and output JSON. `SpeechTranscriptionService.swift` handles on-device transcription; `MeetingAnsweringService` and `ModelRequestQueue.swift` handle model work and serialization.
- `MeetingLibraryService.swift` and `RecorderDatabase.swift` own the meeting library and SQLite persistence. `MeetingRetrievalService.swift` and `MeetingAnsweringService.swift` implement transcript retrieval and question answering. `AskQuestionScope.swift` keeps active question-and-answer history in `RecorderModel` while views come and go.
- `MainWindowView.swift`, `MeetingDetailView.swift`, `HybridAskView.swift`, and `PermissionsView.swift` contain the main and settings interfaces.

### Library storage

Meeting summaries, timelines, and transcripts are stored in SQLite at
`~/Library/Application Support/LocalRecorder/localrecorder.sqlite3`. Managed
audio tracks are stored in the sibling `Recordings/` folder.

To back up the local library, quit Local Rewind and copy the entire
`~/Library/Application Support/LocalRecorder/` folder.

### Validation prerequisites

Build and tests use Swift tools 6.2 and the package declares macOS 14 as its platform minimum. Run the app bundle script on an Apple-silicon Mac. Apple’s on-device Speech transcription is available on macOS 26 or newer; system audio capture requires macOS 14.2 or newer.

Use the full Xcode installation as your active developer directory. Before building or testing, install its optional Metal Toolchain component so MLX can compile its Metal shaders. In Xcode, go to **Settings → Components → Other Components** and click **Get** next to **Metal Toolchain**, or run the command below. See [Apple’s Metal Toolchain installation instructions](https://developer.apple.com/documentation/xcode/downloading-and-installing-additional-xcode-components#Download-and-install-the-Metal-Toolchain).

```sh
xcodebuild -downloadComponent metalToolchain
```

Run the unit tests from the project root with `swift test --package-path app`. For the real app bundle, use `./app/build-app.sh`; `swift build` alone does not update the app bundle.

If the first `swift test` run on Xcode 27.2 exits with a bus error while compiling dependencies, rerun `swift test --package-path app` without cleaning the build directory.

```sh
./app/build-app.sh
open "Local Rewind.app"
```

The app targets Apple silicon Macs. macOS asks for Microphone permission when recording starts. System audio uses Core Audio process taps on macOS 14.2 or newer and requests System Audio Recording Only permission. No screen or video capture is used. Earlier macOS versions support microphone recording only. Browser titles and URLs use separate Automation permission. Existing Screen Recording access can be revoked in System Settings.

Transcription uses Apple’s modern Speech framework (`SpeechAnalyzer` + `SpeechTranscriber`) on-device and is available on macOS 26 or newer. Transcript segments are stored in SQLite with the meeting library.

The app cannot universally read a meeting app’s mute state: conferencing apps apply mute internally, after Local Rewind’s raw microphone input. Use Pause/Resume for a dependable privacy control.

Meeting detection uses the frontmost app or the active browser tab's title and URL, then asks the user whether to record. It supports common native meeting apps and browser meeting pages in Chrome, Safari, Edge, Brave, and Chrome Canary.

The recording prompt has Start recording and Not now actions. It is shown once for the same app process or browser meeting page, even if you switch away and return. Recent prompts are remembered across app relaunches. macOS notification permission must be allowed for reminder banners to appear.

Model debug buttons and generation logs are disabled by default. Enable them with
`LOCAL_REWIND_DEBUGGING=1 ./app/build-app.sh`. Rebuild without it to disable debugging again. Existing debug logs are retained.

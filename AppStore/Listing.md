# Local Rewind

## App Store Connect setup

| Field | Value |
| --- | --- |
| Platform | macOS, Apple silicon |
| Seller | Individual account, pending enrollment verification |
| Version and build | 1.0 (1) |
| Bundle ID | com.localrecorder.app |
| Proposed SKU | localrewind-mac |
| Primary language | English (U.S.) |
| Category | Productivity |
| U.S. base price | US$19.99, one-time purchase |
| Subtitle | Private meeting recorder |
| Keywords | audio,transcribe,notes,minutes,voice,summary,call,interview,action items,playback,transcript,offline |
| Support | https://localrewind.com/#contact |
| Marketing | https://localrewind.com/ |
| Privacy policy | https://localrewind.com/privacy/ |

## Promotional text

Record both sides of a call from the menu bar. Find decisions, replay a discussion, and ask questions about your meetings on your Mac.

## Description

What did we agree to? Who’s sending the preview? Local Rewind turns a conversation into a searchable record you can come back to. Your audio and transcripts stay on your Mac by default. The meeting assistant runs on your Mac, too.

Record from the menu bar

• Capture your microphone and the audio playing on your Mac on separate tracks.
• Pause for a private aside and resume when you’re ready.
• Get optional calendar reminders. On macOS 14.2 or later, Local Rewind can also remind you when another app has used audio input for about a minute.

Review a meeting

• Read a timestamped transcript with separate labels for you and the meeting.
• Review a summary, action items, and notes organized by topic.
• Ask a question about a meeting or a project and check the source passages.
• Group recordings into projects and export audio and transcripts.

Keep control of your files

Local Rewind works without an account or subscription. You choose where to save recordings. Choosing a synced folder or sharing an export can send copies outside your Mac.

Requirements

An Apple silicon Mac with macOS 14 or later is required. System audio capture requires macOS 14.2 or later. Automatic transcription and the features that depend on it require macOS 26 or later and supported speech assets. Assistant features use Apple’s on-device model where available or an optional Qwen model. Model and language downloads need an internet connection and disk space.

Get everyone’s permission before recording. System audio can include sounds from other apps. Muting your meeting app may leave the microphone recording active. Use Pause or Stop in Local Rewind.

## App Review notes

No sign-in or test account is needed. For the full workflow, use an Apple silicon Mac with macOS 26 or later. Open Local Rewind, complete setup, and look for the waveform in the menu bar. Click it and choose Start recording. Allow the microphone. System Audio Recording Only is optional and uses Core Audio taps. No screen or video capture is involved.

Speak a few sentences about a sample project, pause and resume, then choose Stop recording. The red dot and timer indicate an active recording. Open the app from the menu bar and select the saved meeting. The first transcription may require Apple speech assets. For summaries and questions, use an available Apple model or download Qwen under Settings → Assistant. Optional model downloads fetch data files from Hugging Face. Meeting content is processed locally.

Notifications and Calendar access are optional. On macOS 14.2 or later, reminders check Core Audio process input status locally. This does not capture audio, read tabs, or request Accessibility or browser Automation. Recording begins only after a user action. The privacy policy is available in Settings → General. Choose a custom recording folder only if you want to change where new audio is stored.

## Submission checks

- Confirm the individual team, app name and bundle ID availability, copyright, reviewer contact details, territories, and release timing in App Store Connect.
- Confirm the Paid Apps Agreement, tax forms, and banking status. Set the U.S. base price above.
- Complete Apple's age rating, content rights, privacy, and export compliance questions. Verify the model providers' handling of download metadata before making final privacy declarations.
- Upload the three Mac screenshots in numerical order. They show the project's sample meeting.
- Use the signed Store build to test permissions, both audio tracks, transcription, local models, archive transfer, and custom folder access across restarts. Keep a separate backup of the direct-build library. Store and direct builds can have separate storage locations.

## Privacy and export review

The app processes audio, transcripts, questions, and calendar details on device. It uses no advertising or analytics SDK. Opening a meeting link, sharing notes, and choosing a synced recording folder are user actions. Local Rewind uses Apple’s CryptoKit for SHA-256 digests of transcript revisions.

The two optional models download from Hugging Face. Its [privacy policy](https://huggingface.co/privacy) describes automatic logging of IP addresses, session details, and device information. Check which logs apply to anonymous model downloads and their retention before certifying the [App Privacy answers](https://developer.apple.com/app-store/app-privacy-details/). Review the linked packages and the [export compliance questions](https://developer.apple.com/help/app-store-connect/manage-app-information/overview-of-export-compliance/) before setting an encryption exemption.

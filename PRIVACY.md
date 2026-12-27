# Parla — Privacy Policy

Effective date: December 27, 2026

This policy covers Parla for Android and Parla for Mac. They work differently, so each has its own part below. It does not cover the iPhone app.

# Parla for Android

Parla is an Android dictation app developed by Daksh Jain. No Parla account is required. The app has no advertising or analytics SDKs. The developer does not receive your recordings, transcripts, history or API keys, and does not sell your data.

## Microphone and on-device speech recognition

Parla records audio only when you start it yourself: a dictation or spoken command from the floating control, a note, a voice template or a microphone test. The microphone test stays in memory and is never saved. Speech recognition runs on your device using a model you choose and download. Audio is never uploaded by Parla, including when you enable AI cleanup, have a provider write your notes or retranscribe recovery audio.

Models are downloaded over HTTPS from huggingface.co and its model-delivery hosts. Downloads start at your request. These services receive normal connection information, including your IP address and the requested model file; Parla does not send them your recordings, transcripts or provider credentials. Their own privacy policies apply to their handling of connection information.

## Optional AI text processing

You can use local transcription without configuring an AI provider. If you enable AI cleanup or a rewrite/translation preset and configure a provider, Parla sends transcript text directly to Anthropic or the OpenAI-compatible endpoint you choose. Requests use HTTPS; unencrypted HTTP is allowed only to a server on your own device or private network. If you add and confirm backup providers (up to two), they may receive the same request when cleanup fails. Parla authenticates using the API key you configure, where required. The developer does not proxy these requests.

The request can also include your dictionary words, snippet triggers and expansions, selected style, rewrite/translation instructions, and formatting instructions for the type of destination field. It does not include recorded audio or the other app's package identifier. Local dictionary and snippet features can also work without a provider request.

Existing text in another app's field stays on your device, with two exceptions that you control:

- **Text you select.** When you select text and tap Command or Preset on the floating control, Parla sends that selection and your spoken or saved instruction to your provider so it can be changed. This needs AI cleanup to be on, and nothing is sent until you tap.
- **Nearby text.** This is off by default. If you turn it on for an app in Profiles, after reviewing what is sent and where, Parla sends up to about 256 characters before the cursor with each dictation in that app. Text after the cursor is not sent, and Parla does not save nearby text. Password, private, email and web-address fields are skipped, and browsers, terminals, code editors and password managers that Parla recognizes cannot use it. You can turn it off in the same place, and changing the related profile, cleanup or dictionary settings turns it off until you review it again.

Notes have a separate control. **Write notes** in Settings is off by default. If you turn it on, Parla sends the transcript text of your notes to the provider you configured, which writes the summary and points. The recording itself is not sent. With it off, a note keeps its recording and transcript on your device and nothing is sent.

Your chosen provider receives the submitted text and normal connection information and handles them under its own terms and privacy policy, including its retention and processing practices. Choose a provider and endpoint you trust. To avoid these text-processing requests, turn off AI cleanup and Write notes, and make sure no app profile has cleanup set to **On**, which overrides the main switch for that app. Previously submitted data remains subject to the provider's policies.

## API keys and local storage

Saved API keys are encrypted on your device using AES-GCM with a key held in Android Keystore. Each saved credential is bound to the provider and endpoint you authorize. You can remove the saved key in API connection settings. Parla does not send it to the developer or include it in model downloads.

Settings, dictionary, suggested dictionary corrections, snippets, profiles, notes and text history are stored in the app's private storage on your device. Text history can be disabled, and individual entries or all saved history can be deleted in the app. Disabling new history does not delete existing entries. If you explicitly copy, share or export text, the clipboard, receiving app or chosen file destination receives that text at your direction.

Recovery audio is separate from text history. On new installations, Parla defaults to retaining failed or interrupted completed recordings locally for seven days, with controls to disable retention or choose 1–30 days. Successful ordinary dictation disposes of its audio even if later text cleanup fails. Canceled and private-session recordings are discarded after active readers finish. Recovery audio can be played, retranscribed on the device, deleted individually, or cleared in Settings → Recovery audio. Retranscription keeps the source recording until deletion or expiry. Retention cleanup runs when the app handles its recording storage; it may not run while the app is inactive.

Notes keep their audio. A note's recording stays on your device with its transcript until you delete the note. If you turn off **Keep audio** for a note, its recording expires seven days after it was made and is removed the next time the app checks your notes; the words stay. Deleting a note deletes its recording, transcript and written notes.

When you open an audio file to transcribe it, Parla makes a temporary private copy in its cache and transcribes it on your device. That copy is deleted when you choose another file or leave the screen; if the app stops first, it is deleted the next time you open that screen. **Save a copy and transcribe** keeps a separate copy and its transcript, even if text history is off. Both expire after seven days and are removed the next time the app checks its saved files.

Notes, saved audio files, recovery audio and provider-key files are stored in Android's no-backup directory. The app also disables Android cloud backup and excludes its private data from Android backup and device transfer rules. Removing the app removes its app-private data; files you explicitly exported or shared remain in their chosen destinations. You control deletion of those copies separately. Short-lived original/result text may also be retained in memory for up to five minutes and is lost when the process ends. If a history entry cannot be saved, Parla keeps it in memory so you can try again: up to ten entries, each until you save or discard it, a newer one takes its place, or the process ends.

## Accessibility service and floating control

Parla's accessibility service is an optional text-insertion feature, not an accessibility tool intended primarily for people with disabilities. You enable it yourself in Android settings. It accesses the focused editable field and relevant window/keyboard metadata to insert the text you dictate into the field you chose and to guard against writing into a different or changed field. It checks sensitive/password-field metadata before reading field text. For up to one minute after inserting, it also watches that same field to see whether you correct a word Parla wrote, so it can suggest a dictionary entry; private fields are not watched, and suggestions stay on your device until you add or dismiss them. Existing field text is used locally for these purposes and is not sent to an AI provider, except the text you select for a change and the nearby text you turn on for an app, both described above. The service does not take screenshots, and it does not use, keep or upload text from other fields or the rest of your screen.

The display-over-other-apps permission shows the floating dictation control. A foreground service keeps that user-enabled control available and records microphone audio only when you start a dictation, a spoken command or a note. These permissions are not used for advertising or tracking.

## Accounts and children

Parla has no account system, ads, analytics, data brokerage or sale of personal data. It is intended for adults aged 18 and older and is not directed to children. You do not need to contact the developer to delete local history, notes or recovery audio.

# Parla for Mac

Parla for Mac needs no account and has no ads, analytics or crash reporting. By default it turns speech into text on your Mac. Audio leaves only if you choose cloud transcription, and text leaves only through an AI provider you set up. Both go straight from your Mac to the service you chose, with your own key if it needs one. The developer has no server in between and does not receive your recordings, text, history or keys.

## Recording and transcription

Parla records when you start a dictation, a spoken command, a note, a voice template or a microphone test. If you turn on **Start dictation instantly**, the microphone stays on between dictations so the first words aren't cut off. Whisper, Parakeet and Apple Speech all transcribe on your Mac.

**Cloud transcription** is off until you choose the Cloud engine and agree to send recordings to the server it names. If you change the server, Parla asks again. Each finished dictation is then sent there as audio, with words from your dictionary, the model name and your language if you set one. If you use Cloud only in some profiles, only dictations in those apps or websites are sent. If the upload fails, Parla uses the Whisper model on your Mac, if you have one that supports your language. Audio from spoken commands, notes, voice templates, imported files and failed dictations you transcribe again is never sent.

## Online cleanup

With Anthropic or an OpenAI-compatible service set up in AI Cleanup, Parla sends the transcript of each dictation it cleans up. The request also holds words from your dictionary, any snippets you spoke, your style or preset instructions, and a general formatting hint such as "email" or "chat". It does not hold audio, the app's name or the web address. If you add and confirm backup services (up to two), they may get the same request when cleanup fails. Cleanup with Apple Intelligence stays on your Mac.

Text already in your apps is sent in two cases:

- **Text you select.** When you use a spoken command or a rewrite preset on selected text, your provider gets that text and your instruction.
- **Nearby text.** Off by default for online cleanup. If you turn it on for an app in Profiles, up to about 256 characters before the cursor go with each dictation there. Password fields, browsers, terminals and code editors are skipped.

**Clean Up Again** in History sends that saved dictation to your provider when you start it. To stop online cleanup, turn cleanup off or choose Apple Intelligence, and check that no app profile turns it on.

## Password fields

Parla won't start a dictation while a password field is active. It checks again before uploading audio, before online cleanup, and before typing or saving. If a password field is active before the upload, the audio is not sent, the Whisper model on your Mac is used if you have one, and online cleanup is skipped. If one is active when a dictation is ready to be typed, the text is dropped and not saved to History. The result of a spoken command or preset is not typed either, but can still be saved to History.

These are checks at set moments, not a constant watch. If you move into a password field while speaking and leave before the next check, those words are treated like any others. Backup cleanup services are not checked separately. Parla relies on macOS or the app to mark a field as a password field. Notes keep recording whatever field is active.

## What is stored on your Mac

Parla keeps its files in your Library folder, under Application Support/Parla. They are not encrypted by Parla.

- **History** keeps your last 50 dictations by default, with the original text, the cleaned text, the app's name and timings. Change the number or turn it off in Data & Privacy. Turning it off does not delete what is already saved. Delete one entry or clear everything on the History page.
- **Recordings.** Unless you turn this off, each dictation's audio is saved while it is transcribed, then deleted once there is a transcript. If transcription fails, the audio is kept for 7 days so you can try again. Set 1 to 30 days, turn it off or delete the audio in Data & Privacy. Expired audio is removed the next time Parla checks its recordings.
- **Notes** (version 0.11.0 and later) keep their recording, transcript and written notes until you delete the note. A note can include audio from one app you choose, which may include other people's voices. If you turn off **Keep audio**, the recording expires after 7 days. Your AI provider gets a note's transcript only if you choose it under **Write notes**; it never gets the recording.
- **Imported audio** is not kept unless you choose to keep a copy. Copies and their transcripts expire after 7 days, or you can delete them sooner.
- **Settings**, dictionary, snippets, suggested corrections and the Scratchpad stay until you change or delete them. To suggest corrections, Parla watches the field it just typed in for up to a minute.
- **API keys** are saved in your Mac's Keychain. Remove them on the Keys or AI Cleanup page.
- **Diagnostics** hold timings and outcomes, not your words. They stay in memory until you quit, and leave only if you export them.
- **A log file**, Logs/Parla.log in your Library folder, records what the app did, not your dictations. It can name the app you were in when Parla refused a password field, and hold the start of an error message from your AI provider. Parla never sends it. You can delete it in Finder.

Moving Parla to the Trash does not remove these files or your saved keys. Delete the Parla folder, the log and the keys yourself if you want them gone.

## Other connections

- Parla asks GitHub for the latest version about once a day, and downloads an update when you choose to install it. There is no switch to turn the check off.
- Speech models you download come from Hugging Face, and Apple Speech files come from Apple.
- When you dictate with online cleanup set up, Parla may first open a connection to your provider to save time. It carries no key and no text.
- If the Witty app is open on the same Mac and its notch is showing, Parla passes it your dictation status and, with **Live preview** on, the latest draft words. If you agree to share keys, the two apps also copy supported API keys to each other. This happens on your Mac, not over the internet.

These services and your chosen providers see normal connection information, such as your IP address, and handle what they receive under their own policies.

# Contact and changes

If you contact the developer by email, the email service receives your message and address, and the developer uses them to respond. Do not include recordings, API keys or other sensitive content unless you choose to share it.

Questions about this policy: **dakshjainn2004@gmail.com**.

Changes to this policy will be published here with an updated effective date.

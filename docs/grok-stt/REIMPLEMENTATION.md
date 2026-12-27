# Grok Speech (xAI) on upstream FluidVoice

This is a fresh build of Grok speech-to-text on upstream FluidVoice main (1.6.12 beta 1). It
replaces the old `feat/grok-streaming-stt` branch, which had drifted 300+ commits behind upstream.
The goal is to keep the old feature set while touching as little upstream code as possible, so
that future rebases stay cheap.

The current base is upstream v1.6.16. Its speech model page lists Grok as an opt-in cloud model and
shows the sign-in options when it is chosen there. Nothing is saved until the user applies the page.
Onboarding and automatic recommendations remain local.

## How it fits

Grok is one more `SettingsStore.SpeechModel` case (`.grokSTT`). `GrokSTTProvider` is an ordinary
`TranscriptionProvider`, so the rest of the app treats it like any local engine. Grok text goes
through the same pipeline as other engines: filler removal, custom dictionary, spoken punctuation,
AI cleanup styles and prompts, history, and typing into the focused field.

| Path | What Grok does |
| --- | --- |
| Dictation preview | ASRService already polls `transcribeStreaming(fullBuffer)` on a timer. `GrokSTTDictationController` turns each poll into a push: it sends only the 100 ms frames the socket has not seen, then returns the socket's live transcript. |
| Dictation stop | `transcribeFinal` sends the remainder, sends `audio.done`, and waits for `transcript.done`. Interim text is never treated as final. If the socket times out, drops, or returns nothing before `transcript.done`, the whole recording is uploaded once over REST. |
| Dictation failure | `GrokSTTRetryCenter` keeps the audio in memory for 15 minutes and shows a Retry / Dismiss panel. A retry re-uploads over REST and applies local cleanup. If the failed recording was an ordinary dictation, the text then goes through ContentView's `reprocessDictationText`, the path behind upstream's "reprocess last dictation": the original shortcut’s cleanup provider, prompt and style from the stop snapshot, then history. The retry discards the original field, preceding text and screen context. It is typed only into the field that had focus when Retry was clicked, and only if that field still has focus when cleanup ends. If focus moved, the text stays in history and is offered with a Copy button. If a new recording started, the delivery stops without touching that recording. ContentView reports what each empty result was (`noteEmptyResult`); an Edit, Command, prompt-test, cancelled or onboarding capture is never typed, only offered for copying. Dismissing, or starting a new recording, cancels a retry in flight. |
| Files | `prefersNativeFileTranscription` sends WAV, MP3, M4A, AAC, FLAC, OGG and Opus files to REST as-is. Other formats are decoded to 16 kHz mono and uploaded as WAV, in requests of up to 20 minutes. The local API uses the same paths. |
| Meetings | Upstream's default meeting backend always uses local Parakeet. While Grok is selected and the meeting's language is one Grok accepts, `MeetingProcessingPipeline` asks `GrokMeetingBackends` for a Grok backend instead. On Apple Silicon that is `GrokMeetingNemotronBackend` (`hosted-grok-stt-nemotron-3-v1`), which runs upstream's canonical pipeline: it wraps `MeetingParakeetNemotronBackend` and hands it a runtime whose speech step uploads each stretch of audio to xAI and returns xAI's word timings (`GrokMeetingASRSession`, at most 20 minutes per request, three tries for a failure that waiting can fix). Epoch order, audio materialization, local Nemotron speaker detection, word-to-speaker assignment, coverage receipts and transcript assembly are upstream's, unchanged. The wrapper re-plans and re-stamps the evidence under its own identity so a saved attempt says xAI transcribed it, and it fails the whole attempt on a failed upload instead of publishing a partial transcript. On Intel Macs, Grok keeps the older in-pipeline workflow (`GrokMeetingTranscriptionBackend`, `hosted-grok-stt-legacy-v1`), where `MeetingProviderLanguagePin` pins Grok to the meeting's language. A meeting in a language Grok lacks stays with upstream's local backend, so it is transcribed on the Mac and its audio is not uploaded; this covers new meetings, retries and Redo transcript alike. |
| Meeting live captions | While Grok is selected and accepts the meeting's language, each audio track gets a `GrokMeetingLiveRecognizer` instead of the local caption model: one streaming socket for the microphone and one for the other participants. `MeetingLiveTrackEngine` already takes an injected recognizer, so the engine, its timing and the caption UI are upstream's. Socket text is handed to the engine only inside `processBufferedAudio`, one finished utterance at a time, which is the contract the local model keeps. A lost socket closes the caption on screen with the text that arrived, buffers up to 10 seconds of audio and reconnects; a second failure shows upstream's "captions hit an error" state once, and a sign-in problem stops captions for that meeting. The socket closes 5 seconds after audio stops. While a meeting is paused, upstream feeds captions silence; `GrokMeetingPauseGate` passes on the first 3 seconds, so xAI ends the open phrase, and then nothing, so the socket closes. It reconnects on resume, and a phrase that was still open is closed with the text that had arrived, at its own time from before the pause. The final upload does include the paused stretch, as silence. Captions stream the whole meeting to xAI on top of the final transcript's upload, so a Grok meeting sends its audio twice. Every other meeting keeps the local captions. |
| Credentials | API key mode reuses the xAI key saved under Cloud AI Providers. Grok CLI session mode reads `~/.grok/auth.json` read-only and refreshes it by running `grok`. Until the user picks a mode, Grok uses the xAI key if one is saved, otherwise a Grok CLI session if one is on disk. `prepare` saves that choice, so adding a key later never moves a CLI user onto API billing. `prepare` only checks that the selected sign-in exists. Resolving and refreshing happen per request, so a failure keeps the recording for Retry. Errors never switch modes. |
| Cursor sessions | Since its 2.0 releases the `grok` CLI signs in through Cursor and saves a `cursor::session` entry whose token xAI answers with HTTP 400. Each stored entry is therefore tied to the service that issued it (`GrokSTTService`), and a bearer only goes there. A Cursor bearer goes to `aiserver.v1.AiService/TranscribeAudio` at the entry's `api_origin`, which must be HTTPS on `cursor.sh`: one WAV clip and a language in, text out, protobuf over the Connect protocol. That is the route the CLI's voice mode uses (`xai-grok-voice` `clip.rs` in xai-org/grok-build describes it; the message shape is Cursor's). `GrokSTTRESTClient` switches on the credential, sending at most five minutes per clip and cutting at a quiet moment. `GrokCursorPreviewSession` provides the live preview by re-transcribing. The endpoint has no streaming, word timings or keyterms, so `GrokSTTRESTClient` refuses meeting uploads to Cursor on every try (on Intel, where meetings use the ordinary upload calls, `GrokMeetingUpload` marks them) and `GrokSTTSavedSignIn` keeps meetings and captions on the local engine. Neither endpoint is documented for other apps, so either may change. When the file holds both kinds, a live xAI sign-in wins, unless xAI has refused it. API keys the CLI keeps in the same file (`xai::api_key`) are ignored, because this mode promises not to use API billing. |
| Spoken Send | Upstream sends once the live preview includes the last voice it heard, and dates a preview by when its audio was sampled. Grok's text trails the audio, so a preview reports `previewCoveredSamples`, taken from the last word in the text (or, once xAI ends the utterance, from its full span), and `StreamingPreviewCaptureClock` turns that into a capture time. Text and coverage are read as one snapshot (`GrokSTTLivePreview`), so a shorter revision takes back what the longer guess covered. An utterance-final also counts the 400 ms of silence xAI waits for. Without timing from xAI, or if noise after the last words never shows up in an event, the countdown gives up after upstream's 4 seconds rather than send early. |
| Dictionary training | Not supported. The "Add word" wizard goes from the word to typed spellings (`DictionaryWordWizardStep.available(with:)`) and says why. The provider still throws a clear error if asked. |

## Upstream files touched

Everything else lives in new files under `Sources/Fluid/Services/GrokSTT/`,
`Sources/Fluid/UI/GrokSTT/` and `Sources/Fluid/Persistence/SettingsStore+GrokSTT.swift`.

- `SettingsStore.swift`: adds the `.grokSTT` case and its switch arms, `Provider.xai`, and `isCloudEngine`.
- `ASRService.swift`: adds the provider cache, factory arms and streaming lifecycle hooks. Starting a capture tells `GrokSTTRetryCenter` that a recording is starting, on any engine, so an older failure can never type over it.
  the generic `LiveSessionTranscriptionProvider` seam (`recordingSessionWillStart` in `start()`,
  `recordingSessionDidCancel` in `stopWithoutTranscription`).
  `processStreamingChunk` dates each preview through `StreamingPreviewCaptureClock`.
- `TranscriptionProvider.swift`: `ASRTranscriptionResult.previewCoveredSamples`, `nil` for every other engine.
- `SpokenSendParser.swift`: `SpokenSendQuietGate.notePreview` may move back, never before the recording's start, because Grok can revise its text to cover less.
- `SpeechModelInstallationSnapshot.swift`: Grok counts as built in.
- `ContentView.swift`: three hooks. `initializeHotkeyManagerIfNeeded` installs `GrokSTTRetryCenter.deliverRecoveredDictation`; the empty-result branch of `processStoppedTranscription` calls `noteEmptyResult`; and `reprocessDictationText` takes an optional `GrokSTTRecoveredDelivery`. It asks the delivery before typing, passes `allowsOutput` as `isOutputValid` to upstream's focus-restore and paste steps, reports `didType` when the paste command is out (so upstream's later clipboard settlement still sees a valid output), and checks `isSuperseded` before tearing the overlay down. Without a delivery it behaves as upstream wrote it.
- `BackupService.swift` and `SettingsStore.swift`: the optional `grokSTT` backup field, written in `makeBackupPayload` and read in `restore`. It holds the sign-in mode, the CLI path and the language, never a key or token.
- `Meeting/MeetingProcessingPipeline.swift`: four one-line hooks, all through `GrokMeetingBackends`. The default backend choice asks it first, and ignores a saved preference that names Grok, so only the selected engine sends a meeting to xAI; the two places that special-case upstream's Nemotron backend (preparing the speaker model, and trusting text-overlap echo verdicts) also accept Grok's; and a finished canonical attempt records `grok-stt` as its speech model. `MeetingProviderLanguagePin` also has a `.grok` case, for the older workflow.
- `Meeting/LiveTranscription/MeetingLiveTranscriptionCoordinator.swift`: three edits in `start`. The English-only guard also lets a Grok-captioned language through, and both engines are created with `GrokMeetingCaptions.recognizer(languageCode:)`, which is `nil` (the local model) unless Grok takes the meeting. `setPaused`, called from `MeetingSessionCoordinator.setPaused`, and one guard in `offer` drive the pause gate.
- `Meeting/LiveTranscription/MeetingLiveTrackEngine.swift`: `finishGrokPhraseBeforeGap`, called once in `consume`, ends a phrase left open by a pause (`closeOpenUtterance`) before the resumed audio moves the clock.
- `Meeting/Backend/MeetingTranscriptionBackendRegistry.swift`: registers both Grok backends (two lines). `MeetingTranscriptionBackendTests` expects them in the default registry.
- `AISettingsView.swift` (the xAI filter), `ModelsScreen.swift`, `SpeechModelPicker.swift`, `VoiceEngineSettingsViewModel.swift`,
  `VoiceEngineLanguageCatalog.swift`: the xAI model card and sign-in check, the credentials panel and
  its draft, Grok's languages, and no Delete button for cloud engines.
- `FileTranscriptionView.swift`: the upload notice names the service the audio goes to (`GrokSTTSettingsCopy.fileUpload`).
- `MeetingModels.swift`, `MeetingProcessingPipeline.swift`, `MeetingRecordingSettings.swift` and `MeetingSessionCanvases.swift`: the unsupported-language messages say that a Grok-only language needs an xAI sign-in.
- `CustomDictionaryView.swift`: the wizard's four routes into recording go through `showLearningStep`.
- `AutomaticDictionaryCorrectionOverlay.swift`: no "Train by Voice" for cloud engines.
- `Fluid.xcodeproj/project.pbxproj`: registers the test files. Sources use synchronized folders.

On a rebase conflict, re-apply these hooks by hand. They are small and mechanical.

`LiveSessionTranscriptionProvider` is engine-agnostic, so another cloud streaming engine could plug in
without touching ASRService again.

This work stays on Ben's fork. Upstream FluidVoice is local-models only and does not take cloud engines,
so none of it is proposed upstream. Never commit a personal `DEVELOPMENT_TEAM`: build signed with
`./build.sh` (or `FLUIDVOICE_DEVELOPMENT_TEAM=... ./build.sh`), which leaves the project file unchanged.

## Behavior and follow-ups

- Retried Edit and Command captures remain copy-only so a late retry cannot edit a new selection or execute a command.
- Meeting setup and Redo offer the union of local and Grok languages while Grok is selected. Stored sessions remain readable after switching back to a local engine.
- File selection, meeting settings and Redo disclose cloud processing. Onboarding remains local.
- Build keyterms off the main actor if the custom dictionary gets large.

## Tests

The test files live in `Tests/FluidDictationIntegrationTests/GrokSTT*Tests.swift`:

- Ported: audio converter, CLI auth store, credential resolver, keyterms, log redaction, REST client,
  transcript assembler, and WebSocket session.
- `GrokCursorTranscriptionTests`: Cursor sessions (which entries are usable, that their token never goes to xAI, the wire format, clips and the preview).
- New: dictation controller (frame accounting, backpressure, handoff, REST fallback, generations,
  cancellation) and language/settings.

Upstream's tests run inside the FluidVoice Debug app and read its saved settings, and many of them
start real meeting coordinators and pipelines. So that Grok being the selected engine in FluidVoice
Debug can never make those tests open caption sockets or upload fixture audio to xAI,
`GrokSTTSavedEngine.isFollowed` starts false under XCTest: meetings then ignore the saved engine. A
test that means to exercise Grok's choice sets it to true for its own duration.

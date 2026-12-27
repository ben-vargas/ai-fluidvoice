# FluidVoice Plus

**FluidVoice Plus is a personal fork of [FluidVoice](https://github.com/altic-dev/FluidVoice) that adds cloud speech-to-text through Grok Speech (xAI).**

Upstream FluidVoice is a local-first macOS dictation app, and it intentionally ships on-device speech models only. FluidVoice Plus keeps all of that and adds one opt-in cloud engine. It is not affiliated with or endorsed by FluidVoice or Altic, and none of these changes are proposed upstream.

For everything that isn't covered here (features, settings, local models, building from source), see the upstream [README](../README.md).

## What's different from upstream

| | Upstream FluidVoice | FluidVoice Plus |
| --- | --- | --- |
| Speech engines | On-device only (Parakeet, Nemotron, Cohere, Qwen3, Apple Speech, Whisper) | All of those, plus **Grok Speech (xAI)** as an opt-in cloud engine |
| Where audio goes | Stays on your Mac | Stays on your Mac, unless you select Grok Speech. Then dictation, file, meeting and local-API audio is sent to xAI (meetings only in a language Grok supports). |
| App name and bundle ID | FluidVoice, `com.FluidApp.app` | FluidVoice Plus, `com.FluidApp.app.plus`. It installs next to the official app, with its own settings and permissions. |
| Analytics | PostHog key included | PostHog key removed from the build, so no usage analytics are sent |
| Updates | Built-in updater installs upstream releases | Updated by rebuilding from this branch. The built-in updater can't replace FluidVoice Plus, because upstream releases have a different signing team and bundle ID. Turn off automatic update checks in Settings to hide the offers. |

## Grok Speech

Open **Speech & AI → Speech model → Change**, select **Grok Speech (xAI)**, choose your credentials, and click **Use this model**. It is never a default or an onboarding suggestion.

- **Live dictation** streams over xAI's WebSocket, with interim text in the preview. When you stop, it waits for xAI's final transcript. If the socket fails, the whole recording is uploaded once over REST.
- **Files, meetings and the local API** use xAI's REST endpoint. Meetings get the final Grok transcript when the meeting's language is one Grok supports; a meeting in any other language is transcribed on your Mac by the local engine, as in upstream. Grok meetings run on the same meeting pipeline as upstream's local engine, using xAI's word timings, and speaker labels still come from the local diarizer. Live captions come from Grok too, over two streaming connections (your microphone and the other participants), so a Grok meeting sends its audio to xAI twice: once live for captions and once afterwards for the transcript. Pausing a meeting stops the live stream after a few seconds; the final upload has silence in place of the paused part.
- **The same pipeline as every other engine.** Grok text goes through filler removal, Custom Dictionary, spoken punctuation, AI cleanup styles, history and typing, exactly like a local model. Custom Dictionary terms are also sent to xAI as keyterms, which helps with names.
- **Two ways to sign in, chosen on the same page.** You can use the **xAI API key** saved under Cloud AI Providers (pay-as-you-go API billing), or your **Grok CLI session** (`~/.grok/auth.json`, read-only, refreshed with the `grok` CLI). FluidVoice Plus never switches between them on its own, so billing never changes silently.
- **Grok CLI sessions signed in through Cursor work too.** Since its 2.0 releases the `grok` CLI signs you in through Cursor, and xAI rejects that token. With such a session FluidVoice Plus does what the CLI's own dictation does: it sends dictation and file audio to Cursor (`api2.cursor.sh`), and never sends the Cursor token to xAI. The live preview re-transcribes the recording about once a second instead of streaming. Meetings are transcribed on your Mac (Apple Silicon only), because Cursor returns no word timings, and Custom Dictionary terms aren't sent as hints. A working xAI sign-in is still preferred when the CLI has both.
- **Failed dictations aren't lost.** The audio is kept in memory for 15 minutes behind a Retry / Dismiss panel. A successful retry of an ordinary dictation uses the original shortcut’s cleanup settings, is saved to history when enabled, and typed into the field you had focused when you clicked Retry. If you have moved on, it is offered for copying instead.
- **Languages:** Dictation supports Automatic and 38 explicit languages. Meeting setup and Redo transcript offer all 38 while Grok is selected with an xAI sign-in, along with the local fallback languages. Pronunciation training stays local: with Grok selected, **Add word** takes typed spellings instead of recordings.

How it is built, which upstream files it touches, and the deferred work are in [docs/grok-stt/REIMPLEMENTATION.md](../docs/grok-stt/REIMPLEMENTATION.md).

## Meeting compatibility

FluidVoice Plus and the official app use the same meeting folder. Meetings in Grok-only languages such as Japanese or Korean remain available in Plus, even when you switch to local dictation. Official FluidVoice v1.6.16 can omit these sessions from its history because it does not recognize their language codes. If all sessions use Grok-only languages, the official app may report a history loading error. Use Plus to open them.

Switching back to local dictation keeps your saved meeting language. If that language requires Grok, choose a local language in Recording settings before starting a new meeting, or select Grok Speech again.

## Building and installing

```bash
scripts/build-plus.sh
```

The script builds the Release configuration, signs it with the first Apple Development identity in your keychain, and installs `/Applications/FluidVoice Plus.app`. Your team ID is read from the certificate and passed only on the `xcodebuild` command line, so it never ends up in the project file or in git. If the keychain holds several teams, set `FLUIDVOICE_DEVELOPMENT_TEAM`. Quit FluidVoice Plus before rebuilding.

The app includes a Metal shader, so Xcode needs its Metal Toolchain component. Install it once with `xcodebuild -downloadComponent MetalToolchain`.

For a Debug build with full diagnostic logging, use the upstream `./build.sh`. It produces a separate "FluidVoice Debug" app.

## Branches and releases

The default branch, `plus`, contains FluidVoice Plus. Target `plus` for pull requests and tag reviewed commits on that branch for [Plus releases](https://github.com/ben-vargas/ai-fluidvoice/releases).

The `main` branch mirrors the latest stable [upstream FluidVoice release](https://github.com/altic-dev/FluidVoice/releases/latest), currently **v1.6.16**. When updating the fork, fast-forward `main` to the upstream release tag, then rebase and review the Plus changes against that base.

## License

GPLv3, the same as upstream. See [LICENSE](../LICENSE).

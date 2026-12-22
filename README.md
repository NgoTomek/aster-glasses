# Aster

Aster is a voice assistant for Meta Ray-Ban Display glasses: you talk to it through the glasses, and it answers out loud and puts one short card on the lens, with buttons made for a Neural Band pinch. An iPhone app holds the conversation, a small server keeps the AI keys, and an always-on cloud agent for longer jobs is built but not yet paired with the app.

![Three lens cards: a leave-now alert, step 3 of a bike repair, and a list of running tasks](docs/images/lens-cards.png)

*Previews drawn by the app's own layout code with sample data, not photos through the lens. Fonts and icons look slightly different on the glasses.*

Built in October 2026. This is a cleaned copy published as one commit; the working history stays private because it holds personal notes.

## What it does

| Feature | State at 30 October 2026 |
|---|---|
| Voice conversation with cards on the lens | Used on the glasses throughout October |
| Quick web search and longer research in the background | Used on the glasses |
| Memory you can ask about, encrypted on the phone | Has saved items in sessions on the glasses; recall not yet checked there |
| "Leave now" alerts from your calendar and live London transport times | Built with automated tests, not yet checked on the glasses |
| Voice memos with a summary and to-dos | First try on the glasses saved nothing; fixed since, not yet rechecked on the glasses |
| Questions about one photo from the glasses camera | Built with automated tests; the first tries on the glasses stopped at the camera permission, not yet rechecked |
| Always-on cloud agent | Installed on a cloud machine and tested against a stand-in, not yet paired with the app |

## How it works

```
glasses mic -> iPhone app -> WebRTC -> OpenAI Realtime -> reply in the glasses speakers
                  |
                  |-> lens: one card and at most two buttons
                  |-> server: opens the voice session, search, research, summaries
                  `-> cloud agent: longer jobs on an always-on machine (not paired yet)
```

| Folder | What is in it |
|---|---|
| `ios/` | The iPhone app, its Live Activity widget and its share extension |
| `backend/` | The server. It holds the AI keys, so they never reach the phone |
| `web-companion/` | The web page used to pair the glasses |
| `machine/` | The cloud agent: setup scripts and the bridge that connects it to Aster |
| `tools/` | Benchmarks and log analysis |

## Tech stack

- **iPhone app:** Swift, SwiftUI, Meta Wearables Device Access Toolkit 1.0.0, WebRTC, Core ML, SQLite
- **Server:** Python, with Cloud Run and Firestore when hosted
- **AI:** OpenAI Realtime for voice; OpenAI, Gemini and Claude models for search and research
- **Cloud agent:** OpenClaw on a Google Cloud machine, with a Python bridge
- **Web page:** plain HTML, CSS and JavaScript

## Run it

**Server.** Needs Python 3.14. No key is needed to start it; set `ASTER_OPENAI_API_KEY` for the AI features.

```sh
cd backend
python3 server.py        # http://127.0.0.1:8767
```

**Tests.** No glasses or keys needed. The JavaScript tests need Node 18 or later.

```sh
(cd backend && python3 -m unittest discover -s tests && node --test tests/*.test.mjs)
(cd web-companion && node --test tests/*.test.mjs)
python3 -m unittest discover -s tools
python3 tools/m5bench/test_m5bench.py && python3 tools/providerbench/test_bench.py
```

The cloud agent's tests also need `websockets` and `shellcheck`; see [machine/README.md](machine/README.md).

**iPhone app.** Needs Xcode 26.2, XcodeGen and iOS 17.2 or later.

1. Run `cd ios && xcodegen generate && open AsterPocket.xcodeproj`.
2. Choose your own team, and change the bundle id `app.aster.pocket` and the app group `group.app.aster.pocket.inbox`.
3. Start a server on your own network ([how](backend/tools/dev_voice_server.md)) and enter its address in the app's developer settings. The addresses in this copy are placeholders.
4. To use the glasses you need a Meta developer account with Developer Mode on.

This is a development build. It uses experimental toolkit features that Meta does not allow in released apps.

## Privacy

- The microphone opens when you start a conversation and stays open until you pause or leave. Audio goes to OpenAI while it is open.
- During a voice memo only the wearer sees the REC dot, and no light shows on the glasses. Tell the people around you before you record.
- The default profile suits one person's own build: it saves memories automatically, keeps every conversation as plain text in the app's Files folder until you delete it (off-the-record parts are left out), uses your city, turns on camera questions, and turns off the reminder that the microphone is still open. Set `personalUse` to `false` in `ios/AsterPocket/Shared/ExperienceTypes.swift` before the first launch to change that.

## What differs from the private version

- Server addresses, project names and signing details are placeholders. Names and personal details in the tests are made up.
- Recordings of real sessions on the glasses were left out, with the tests that replayed them. Some comments and tests still quote short timings from those sessions.
- Two files adapted from Meta's sample app were left out. A small stub stands in for them, so a camera question waits for the full photo.
- Code comments mention planning documents that are not included.

## Licence

[MIT](LICENSE), for this project's own code. Meta's toolkit is downloaded by Xcode, stays under Meta's developer terms and is not covered by this licence. Other components are listed in [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md). Powered by TfL Open Data. Weather data by [Open-Meteo.com](https://open-meteo.com/).

This is an independent project. It is not affiliated with, sponsored by or endorsed by Meta or Ray-Ban. Meta, Ray-Ban and Neural Band are trademarks of their owners.

Found a security problem? Open an issue asking for a private contact, and leave the details out of it.

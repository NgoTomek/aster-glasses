# Third-party notices

Aster Pocket uses or may adapt the third-party software below.

**Adapted source.** Every source file that adapts third-party code must:
- keep the original copyright and permission notice in its header;
- be listed in "Adapted files" below.

## Adapted files

Each listed file carries its original notice in its header. No code from Meta's sample apps is included.

| File | Adapted from (repo, commit, path) | Licence |
|---|---|---|
| `ios/AsterPocket/Glasses/LensDisplay.swift` | hermes-glasses @cc6b31af, `HermesGlasses/Services/HermesDisplayManager.swift` | MIT, © 2026 Prasanth Sasikumar |
| `machine/bridge/tests/openclaw_protocol_subset.json` | `@openclaw/gateway-protocol` 2026.9.34, `protocol.schema.json` (definitions copied unchanged) | MIT, © 2026 OpenClaw Foundation |
| `ios/AsterPocket/Audio/AudioRoute.swift` | hermes-glasses @cc6b31af, `HermesAudioManager.swift`; OpenVision @1e88c3f2, `AudioSessionManager.swift` | MIT, © 2026 Prasanth Sasikumar; MIT, © 2026 OpenVision Contributors |

`Glasses/LensCards.swift` (adapted from hermes-glasses `HermesDisplayScreens.swift`) was deleted in the 2026-10-01 P0 cleanup; the lens is now drawn by `Glasses/LensCardsRenderer.swift`, which is Aster's own code.

Not adapted (by rule): OpenVision's `!isModelSpeaking` input gate and device-held API key; any VisionClaw / OpenGlasses code.

### OpenClaw gateway protocol (`@openclaw/gateway-protocol` 2026.9.34)

```
MIT License

Copyright (c) 2026 OpenClaw Foundation

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

## Dependencies (Swift Package Manager)

### Meta Wearables Device Access Toolkit for iOS 1.0.0

- Source: https://github.com/facebook/meta-wearables-dat-ios
- **Proprietary; not open-source.**
- Used under the Meta Wearables Developer Terms (https://wearables.developer.meta.com/terms), including the Acceptable Use Policy (https://wearables.developer.meta.com/acceptable-use-policy).

The SDK's `LICENSE` file reads:

> DEVELOPER TERMS
>
> By using the Wearables Device Access Toolkit, you agree to our Meta Wearables Developer Terms (https://wearables.developer.meta.com/terms), including our Acceptable Use Policy (https://wearables.developer.meta.com/acceptable-use-policy).

The SDK's own `NOTICE` file lists its third-party components, for example flatbuffers and folly under Apache-2.0. That file must ship with any distributed build.

### WebRTC (stasel/WebRTC binary build 154.0.0)

- Source: https://github.com/stasel/WebRTC

The WebRTC project licence (BSD 3-Clause, as included in the binary xcframework):

```
Copyright (c) 2011, The WebRTC project authors. All rights reserved.

Redistribution and use in source and binary forms, with or without
modification, are permitted provided that the following conditions are
met:

  * Redistributions of source code must retain the above copyright
    notice, this list of conditions and the following disclaimer.

  * Redistributions in binary form must reproduce the above copyright
    notice, this list of conditions and the following disclaimer in
    the documentation and/or other materials provided with the
    distribution.

  * Neither the name of Google nor the names of its contributors may
    be used to endorse or promote products derived from this software
    without specific prior written permission.

THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
"AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
HOLDER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
(INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
```

The WebRTC additional IP rights grant (patents), from https://webrtc.googlesource.com/src/+/refs/heads/main/PATENTS:

```
Additional IP Rights Grant (Patents)

"This implementation" means the copyrightable works distributed by
Google as part of the WebRTC code package.

Google hereby grants to you a perpetual, worldwide, non-exclusive,
no-charge, irrevocable (except as stated in this section) patent
license to make, have made, use, offer to sell, sell, import,
transfer, and otherwise run, modify and propagate the contents of this
implementation of the WebRTC code package, where such license applies
only to those patent claims, both currently owned by Google and
acquired in the future, licensable by Google that are necessarily
infringed by this implementation of the WebRTC code package. This
grant does not include claims that would be infringed only as a
consequence of further modification of this implementation. If you or
your agent or exclusive licensee institute or order or agree to the
institution of patent litigation against any entity (including a
cross-claim or counterclaim in a lawsuit) alleging that this
implementation of the WebRTC code package or any code incorporated
within this implementation of the WebRTC code package constitutes
direct or contributory patent infringement, or inducement of patent
infringement, then any patent rights granted to you under this License
for this implementation of the WebRTC code package shall terminate as
of the date such litigation is filed.
```

The stasel/WebRTC packaging repository (its `LICENSE.md`) is also BSD 3-Clause.

The WebRTC binary bundles further third-party components, such as libvpx, opus, BoringSSL and libsrtp, under their own licences. Gather the complete set of licence texts from the build's `LICENSE` and the upstream `third_party` directory before any distribution beyond development devices.

### bge-small-en-v1.5 (BAAI) — bundled model (Build B, 2 October 2026)

- Source: https://huggingface.co/BAAI/bge-small-en-v1.5 (model card: `license: mit`); code and licence: https://github.com/FlagOpen/FlagEmbedding (`LICENSE`, reproduced below).
- Converted to Core ML fp16 and bundled for on-device memory search (`ios/AsterPocket/Resources/Models/BGESmall.mlpackage`). Nothing leaves the phone: the model runs locally on masked note text.

```
MIT License

Copyright (c) 2022 staoxiao

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### BERT uncased WordPiece vocabulary (`bge_vocab.txt`) — bundled (Build B)

- `ios/AsterPocket/Resources/Models/bge_vocab.txt` is byte-identical to the `vocab.txt` of https://huggingface.co/BAAI/bge-small-en-v1.5 and of https://huggingface.co/google-bert/bert-base-uncased (SHA-256 `07eced375cec144d27c900241f3e339478dec958f92fddbc551f295c992038a3`, checked 2 October 2026), i.e. the original BERT uncased vocabulary from https://github.com/google-research/bert.
- **Apache License 2.0** (Copyright Google; https://www.apache.org/licenses/LICENSE-2.0). The full text is in `LICENSES/Apache-2.0.txt`.

## Allowed sources for adaptation (MIT)

### hermes-glasses (commit cc6b31af1883170c29c724fc48ca4c6b0000414b)

```
MIT License

Copyright (c) 2026 Prasanth Sasikumar

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

### OpenVision (commit 1e88c3f21f4521c953bb8a1e4e60be865e3893b4)

```
MIT License

Copyright (c) 2026 OpenVision Contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

Do **not** copy any of the following from OpenVision:
- its `!isModelSpeaking` input gate;
- its device-held API key handling;
- its `Vendor/` code.

## Run-time content and services (Build A, 1 October 2026)

Nothing below is bundled in the app or the server image; each is reached at run time.

- **Wikipedia / Wikimedia (definition pictures).** Definition pictures are fetched at run time from the Wikimedia REST API (en.wikipedia.org page summary; images from upload.wikimedia.org), shown small with the source line "Wikipedia"; nothing is bundled. Each image remains under its own licence (mostly CC BY-SA or public domain). Wikipedia is a trademark of the Wikimedia Foundation.
- **Open-Meteo (weather in the conversation context).** aster-api asks Open-Meteo's geocoding and forecast APIs for the city the phone sends (no coordinates) and keeps the reading in memory for 30 minutes. Open-Meteo data is offered under CC BY 4.0 ("Weather data by Open-Meteo.com"); the free API is for non-commercial use, so check its terms before any wider use.
- **Quick-search providers.** Quick-search queries (with the local time, time zone and, when that setting is on, the city) go from aster-api to OpenAI and Google (Gemini API, Google Search grounding) at the same time, and to Anthropic only when Google's arm is unavailable or fails. Each is used under its provider's API terms; no provider code is bundled.
- **Longer-look providers (Build B, 2 October 2026).** A longer look (about 10–20 s, up to three web searches) sends the query (with the local time, time zone and, when that setting is on, the city) from aster-api to OpenAI (`gpt-6-luna`, web search) and Anthropic (Claude Sonnet 5.5, web search) at the same time; the first answer that passes the quality gate is used. Anthropic is a recipient whenever `ANTHROPIC_API_KEY` is set and `ASTER_QUICK_RACE` is not `off`. Since the S1023 backend (24 October 2026), Google (Gemini 3.8 Flash, Gemini API with Google Search grounding) is a conditional longer-look recipient: only when Anthropic is unavailable (no `ANTHROPIC_API_KEY`; Gemini is then the second arm from the start) or Claude's arm fails with at least 6 s left, and only when `GEMINI_API_KEY` is set and `ASTER_QUICK_RACE` is not `off`. Used under each provider's API terms; no provider code is bundled.
- **On-device speech (Build B).** When "Transcribe on this iPhone" is on (iOS 26), voice-memo segments are transcribed by Apple's SpeechTranscriber on the phone; segments it cannot transcribe go to aster-api as before.
- **"Show me…" pictures (Patch A2, 2 October 2026).** Pictures you ask for are fetched on the phone from Wikimedia (en.wikipedia.org summary and search; images from upload.wikimedia.org; each image carries its own licence) or from the top quick-search result's page (its `og:image`, read from the page head only: https, at most 512 KB, no cookies, 3 s). Personal use, always shown with its source; nothing is bundled or stored beyond the conversation's memory cache.
- **Transport for London (Time to leave, Wave 2 leave-now, 25 October 2026).** With Time to leave and its TfL switch on, and both your location and the next event's place inside Greater London, the phone asks TfL's Unified API Journey Planner (`api.tfl.gov.uk`) for the route there, directly and never through aster-api: your location rounded to 3 decimal places (about 100 m), the event's place and the time to arrive by. The lines' statuses come with the journey. Anonymous by default; an optional free key from the TfL API portal is kept in the iPhone's Keychain (this device only, never synced) and sent as `app_key`, and request URLs are never logged. Nothing is bundled; answers stay in memory. Used under TfL's transport data terms (based on the Open Government Licence v2.0, with TfL's amendments), which ask for the attribution "Powered by TfL Open Data" and, for OS-derived data, "Contains OS data © Crown copyright and database rights 2016" and "Geomni UK Map data © and database rights [2019]"; TfL's name and logos are never used to suggest any official status.

## Not to be used

- **VisionClaw**: there is no code grant.
- **OpenGlasses**: it is licensed under BSL 1.1.

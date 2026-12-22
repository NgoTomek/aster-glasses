# Running the patched backend on the LAN for desk tests

This is for desk testing the iPhone app against the patched backend before any deploy. Nothing here has been run yet. No server was started when this file was written, and nothing about glasses, Bluetooth or audio has been verified on hardware.

## Why not `python3 server.py --host 0.0.0.0 --port 8787`

The deployed baseline does not support that command:

- `server.py`'s `main()` has no `--host` option.
- `AsterServer` refuses any non-loopback address in local mode ("Use the authenticated hosted runtime to bind beyond localhost").
- Local mode is loopback-only on purpose. `GET /api/status` returns the local token to any caller, so binding it to the LAN would give that token to the whole network.
- Local mode also accepts only `127.0.0.1:<port>` or `localhost:<port>` as the `Host` header, so a phone dialling the Mac's LAN IP would get `403 invalid_host` anyway.

The patch does not weaken any of this, because `server.py` ships to Cloud Run. Use the separate launcher `tools/dev_voice_server.py` instead. It never enters the Cloud Run image: the Dockerfile copies only top-level files, and `.dockerignore` admits only an explicit allowlist. The launcher:

- runs the **authenticated hosted mode** (the device-token, origin and host checks that production uses), with **in-memory pairing**, so no Firestore is needed;
- accepts exactly one `Host` header, `<lan-ip>:<port>`;
- reads the OpenAI key from the **environment** at runtime (`ASTER_OPENAI_API_KEY`, or `OPENAI_API_KEY`) and never prints it;
- stands in for the companion owner: you type the 6-digit pair code shown on the phone into the launcher's terminal, and it claims that code with assistant access. No web companion is involved.

It generates its own owner capability and companion setup code in memory for each run and never prints them. Restarting it forgets every paired device and every cap counter.

## Steps

1. Find the Mac's Wi-Fi address, for example with `ipconfig getifaddr en0`. The phone must be on the same network.
2. In a terminal where the key is already exported in your shell (do not paste it into files or chat):

   ```sh
   cd backend
   # ASTER_OPENAI_API_KEY must already be set in this shell's environment.
   # Optional: a small cap for desk tests (unset = 200 per UTC day; 0 or an invalid value = voice off).
   export ASTER_VOICE_DAILY_CAP=20
   python3 tools/dev_voice_server.py --host 0.0.0.0 --port 8787 --lan-ip <mac-lan-ip>
   ```

   - `--host` is the bind address. It must be `0.0.0.0`, loopback or a private IPv4 address.
   - `--lan-ip` must be a private IPv4 address. The launcher then accepts only `Host: <lan-ip>:8787`.
   - `--origin` defaults to `https://aster-web.example.com`. It is the single `Origin` value the app must send on POST requests (see below).

   On startup it prints only whether the AI is configured and the daily cap.
3. In the app's Settings, set the base URL to `http://<mac-lan-ip>:8787`. The Info.plist ATS exception `NSAllowsLocalNetworking` permits plain HTTP only to local addresses.
4. Start pairing in the app. It shows a 6-digit code. Type the code into the launcher's prompt. The app's poll then sees `awaitingApproval`, and its approve call stores the device token in the Keychain.
5. Start a voice session. The app POSTs its SDP offer to `/api/device/voice/call`, and the launcher forwards it to OpenAI. This is a real, billed Realtime call.
6. Stop the launcher with Ctrl-C.

macOS may ask whether Python can accept incoming network connections. Allow it only for this test.

## Request rules the app must follow (same as production)

- Every POST must carry exactly one `Origin` header equal to the allowed origin. Hosted mode refuses a POST with no Origin (`403 invalid_origin`). This applies to `/api/pair/start`, `/api/pair/poll`, `/api/pair/approve`, `/api/device/ask/stream`, `/api/device/assistant/save` and `/api/device/voice/call`. The `Origin` header is not a credential: the device token is.
- Send `X-Aster-Device` on device routes. Never send `X-Aster-Token` or `X-Aster-Owner` there.
- Do not send `Sec-Fetch-*` headers to `/api/device/voice/call`. Requests carrying them are treated as browser requests and refused with `403 native_only`. URLSession does not add them.

## Cautions

- This is plain HTTP. The device token and the SDP travel unencrypted on the LAN. Use a trusted network, and re-pair against production afterwards.
- Every voice call is a real, billed OpenAI Realtime session. The server cannot end a session. The app must close it at `maxSessionSeconds` (900) and on idle.
- Desk tests on the LAN cannot cover the locked-phone walk test, because the phone leaves the Wi-Fi.

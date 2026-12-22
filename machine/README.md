# Aster's machine

OpenClaw on one always-on Google Cloud VM in London, joined to Aster by `aster-bridge`. The bridge dials out to
aster-api's hands lane and to the OpenClaw gateway on loopback; nothing dials in, and the VM has no external IP.
The wire is `docs/cloud-bridge/WIRE.md`.

Status, 30 October 2026: the setup scripts have run on a real VM, up to pairing. The bridge is not paired with the app
yet and no job has come from the glasses; the bridge itself is tested against the stand-in gateway.

## First set-up (by hand)

Before you start: aster-api needs the hands lane (deploy `backend/` with
`ASTER_HANDS_LANE=on`), and the app needs Settings › Personal › Aster's machine.

1. On your Mac: `machine/setup/gcp-create-machine.sh --dry-run`, then without `--dry-run`. It makes its own project in
   London: an e2-standard-4 VM with no external IP, Cloud NAT, IAP SSH, OS Login and daily snapshots. It prints the
   project id.
2. On your Mac: `machine/setup/gcp-copy-files.sh <project>`, then
   `gcloud compute ssh aster-machine --zone europe-west2-b --tunnel-through-iap --project <project>`.
3. On the VM: `sudo /tmp/aster-setup/setup/machine-setup.sh`. It installs Chrome, the users and OpenClaw, then stops.
4. On the VM: `sudo -iu claw openclaw onboard --install-daemon`. Choose the model provider and paste your own key;
   keep the gateway on loopback with token auth. A monthly spending cap on that key is worth setting.
5. On the VM: `sudo /tmp/aster-setup/setup/machine-setup.sh --continue`. It hands the gateway token to the bridge
   (never shown), starts the bridge and the nightly updater, and runs `aster-bridge pair`, which prints a code and
   four words.
6. On the phone: Settings › Personal › Aster's machine › Pair a machine. Type the code, check that the four words
   match the terminal, then Approve.
7. Check: `sudo -u aster-bridge aster-bridge selftest`. `--job` runs one tiny real job (a few cents of your model
   usage); `--sites` shows whether Google Flights and Skyscanner give results or a challenge page.
   - Its `paired` line posts an empty batch of events with the machine's token. aster-api counts that as hearing from
     the machine: stalled jobs look alive on the phone for up to another 90 s, even while the bridge is stopped.
   - `--quick` is what the nightly OpenClaw update runs. Only the gateway, scopes, methods and questions lines can
     fail it; its `paired` line only warns (the hands lane switched off, aster-api out of reach, the machine unpaired
     or removed), so those never roll back a good OpenClaw update.

Later, and only by hand: sign accounts into the VM's browser through OpenClaw's Control UI over an IAP tunnel
(`gcloud compute ssh aster-machine --zone europe-west2-b --tunnel-through-iap --project <project> -- -L
18789:127.0.0.1:18789`, then http://127.0.0.1:18789/). Only accounts with no saved card.

## Day 2

- Update the bridge: `machine/setup/gcp-copy-files.sh <project>`, then
  `sudo /tmp/aster-setup/setup/machine-setup.sh --bridge-only` on the VM.
- Turn the machine off: `gcloud compute instances stop aster-machine --zone europe-west2-b --project <project>`. The
  phone shows Machine offline.
- Forget the machine: phone › Aster's machine › Forget this machine.
- Undo a bad day (not tried yet): stop the VM; make a disk from last night's snapshot
  (`gcloud compute snapshots list --project <project>`, then
  `gcloud compute disks create aster-machine-restored --source-snapshot <snapshot> --zone europe-west2-b --project <project>`);
  swap it in with `gcloud compute instances detach-disk aster-machine --disk aster-machine` and
  `gcloud compute instances attach-disk aster-machine --disk aster-machine-restored --boot` (both with
  `--zone europe-west2-b --project <project>`); start the VM. Restoring rolls OpenClaw's own state back too.

## OpenClaw versions

`machine-setup.sh` installs OpenClaw's current release and sets `update.channel extended-stable`, which the nightly
updater follows, so the VM runs the extended-stable release or a newer one, not the design's 2026.8.1. The bridge was
checked (25 Oct 2026) against the published `@openclaw/gateway-protocol` schema of these releases, fetched from the
npm registry with their integrity verified, read as data and never installed or run:

| Version | npm dist-tag on 25 Oct | Tarball sha256 |
|---|---|---|
| 2026.8.1 | (the design's) | `f126d80e80a8db30a735ea65a08b62c84bd19c6a4499ee885720dd54a1b9e182` |
| 2026.9.34 | extended-stable | `53af6fff100c5eac869ff89846a1e3e8dae5edac6c28149bf9dc2f1d37afc858` |
| 2026.10.7 | latest | `b3beaabba52f15a3c6a0cdfd98950ef810a35c719e14874f295afae36fff4578` |

- All three speak protocol 4, and every request the bridge builds fits all three. What changed, and what the bridge
  reads differently because of it, is in `docs/cloud-bridge/WIRE.md` §14 item 28.
- `bridge/tests/openclaw_protocol_subset.json` holds the definitions the bridge uses, copied from 2026.9.34's
  `protocol.schema.json` (sha256 `e724d5ace720d4e28be7bfd186422ba4865931d5f4843fc3b7002df900035349`), and
  `bridge/tests/test_schema_fidelity.py` checks the bridge's requests and the stand-in's and fakes' payloads against
  it. The file's own sha256 is pinned there; `aster_bridge/protocol_keys.py` (CHECKED_RELEASES) lists the releases.
- When extended-stable moves on: fetch the new package the same way (a new empty folder, `dist.integrity` checked,
  extracted with Python's tarfile data filter, read as text), diff its schema against 2026.9.34 for what the bridge
  sends and reads, re-vendor the subset if the bridge should follow it, and add the release here, in WIRE.md and in
  CHECKED_RELEASES (a test keeps the three in step).
- hello-ok's method list is discovery, not a complete list: a method it leaves out makes the selftest's `methods` line
  a warning, never a failure, so the nightly updater does not roll back for it.

## What is in here

- `bridge/`: the `aster-bridge` daemon (Python 3.11 or newer; one dependency, `websockets==16.0`) and its unit tests.
- `standin/`: a stand-in OpenClaw gateway for tests and desk rehearsals. Never on the VM.
- `setup/`: the setup scripts you run, the systemd units and the nightly updater.
- `tests/`: the local end-to-end test (aster-api's local lane, the stand-in, the bridge and a scripted phone).

The bridge's state (`state.json`, which holds its token) and `*.token` files never go into git (`.gitignore`).

Tests, from the repository root, with a Python that has `websockets==16.0`:

```
ASTER_REQUIRE_WEBSOCKETS=1 python3 -m unittest discover -s machine -t machine -p 'test_*.py'
```

# machine/setup

The scripts that make and set up Aster's machine (`gcp-create-machine.sh`, `gcp-copy-files.sh`, `machine-setup.sh`,
each explained in its own header), and check B.

## Before and after a real run

- **Carry on with the printed command.** When `gcp-create-machine.sh` stops (an error, a "no", Ctrl-C), its last lines
  give the exact command that carries on with the same project, `--project <id> --yes`, and the end of a run prints it
  too. Use it, not a bare re-run: a bare re-run looks the project up by its labels, and Google's project list can lag
  behind a new project, so seconds after a stop it could make a second one.
- **A new service account takes a minute or more** to become usable. The two role grants for the machine's own account
  are tried up to 10 times, 15 s apart, before the run stops.
- **No call bills API quota to a project.** In SDK 590, gcloud's projects, billing, services, compute and iam groups
  already send no quota project, but only as a fallback that a `billing/quota_project` someone sets later (in gcloud's
  config) would override. `gcp-create-machine.sh` exports `CLOUDSDK_BILLING_QUOTA_PROJECT=LEGACY` as a guard against
  that.
- **Your SSH key in OS Login.** The first IAP SSH (check B, `gcp-copy-files.sh`, or your own `gcloud compute ssh`) adds
  `~/.ssh/google_compute_engine.pub` to your Google account's OS Login profile, with no expiry. (Both scripts stop
  before their first SSH when that key is missing, unless `--allow-new-ssh-key`, or when only half of it is there.) To
  see it and remove it later (`--project` only picks the project whose quota the call uses; the machine project has the
  OS Login API on):
  ```
  gcloud compute os-login ssh-keys list --project=<machine project>
  gcloud compute os-login ssh-keys remove --key-file=$HOME/.ssh/google_compute_engine.pub --project=<machine project>
  ```
- **What enabling Compute Engine makes by itself.** In a new project, Google adds the default compute service account
  (`<project number>-compute@developer.gserviceaccount.com`) with the Editor role, roles/editor, on the project (unless
  an organization policy turns that off), and a network named `default` whose firewall rules allow SSH
  (`default-allow-ssh`) and RDP from anywhere, ICMP, and all internal traffic. Aster's machine uses neither: it has its
  own `aster-vpc` and `aster-machine` service account, and check B's VMs have no service account at all. To remove
  them if you want to (no script runs them):
  ```
  gcloud compute firewall-rules delete default-allow-internal default-allow-ssh default-allow-rdp default-allow-icmp --project=<machine project>
  gcloud compute networks delete default --project=<machine project>
  gcloud projects describe <machine project> --format='value(projectNumber)'
  gcloud projects remove-iam-policy-binding <machine project> --member=serviceAccount:<project number>-compute@developer.gserviceaccount.com --role=roles/editor
  ```
- **The SSH wait.** Check B tries IAP SSH up to 18 times, 10 s apart, while its VM boots (usually it answers within a
  minute or two). A try that fails takes from a few seconds to about 20 s, so in the worst case the wait lasts about
  4-9 minutes before the run gives up and deletes the VM.
- **The standing orders.** `machine-setup.sh --continue` appends `aster-standing-orders.md` to OpenClaw's workspace
  `AGENTS.md`, and both `--continue` and `--bridge-only` replace an older version there with it (one block, from its
  first line to its end line; v1, from the kit of 25 Oct, had no end line and is its 21 lines), keep every other byte
  of the file, leave a current or newer block alone, and stop with nothing changed on a first line without its end or
  on two blocks (`--bridge-only` adds no block where there is none).

## Check B: can a cloud machine see live fares? (PLAN D1)

One command on your Mac: about 10 minutes and about $0.10. It makes a throwaway VM in London inside the machine
project, with no external IP (its traffic leaves through Cloud NAT). The VM loads one Google Flights and one
Skyscanner search (London to Barcelona, one way, two weeks out) in Google Chrome, with a fresh profile and no
accounts. What each page showed is copied back to your Mac, and the VM is deleted.

```
machine/setup/check-b.sh --project <machine project> --dry-run   # every command it would run; runs none
machine/setup/check-b.sh --project <machine project>             # the check
machine/setup/check-b.sh --project <machine project> --cleanup   # deletes a check-b VM a broken run left behind
```

- **Needs** the machine project from `gcp-create-machine.sh` (check B uses its aster-subnet, Cloud NAT and IAP SSH
  rule) and gcloud signed in as a project owner (IAP and OS Login admin). It refuses your-aster-project.
- **gcloud's SSH key:** without `~/.ssh/google_compute_engine` (and its `.pub`) the run stops before it makes
  anything, because gcloud's first IAP SSH would make that key itself, without a passphrase (the script turns
  gcloud's questions off). `--allow-new-ssh-key` lets gcloud make it. Half of the key (only one of the two files)
  stops the run even with that flag: gcloud calls it broken and refuses every SSH (told to overwrite, it deletes the
  half that is there). Restore the missing half, or remove the other one.
- **Results** go to `~/Library/Caches/aster-work/check-b/<stamp>/`. `results/summary.txt` has one line per page:
  results (fares on the page), challenge page (a bot wall), stuck on a cookie page, no fares, or error. Next to it
  are each page's screenshot (`.png`), visible text (`.txt`) and details (`.json`), plus `vm-run.log`. If only part
  came back (no summary), it says so and lists what did.
- **The VM is always deleted:** at the end, after any error and on Ctrl-C (more signals during the delete are
  ignored). Ctrl-C, SIGTERM or SIGHUP during the SSH wait, a copy or the VM half stop that step at once and go
  straight to the delete. A SIGTERM or SIGHUP to the script alone during the VM's create is handled once the create has
  returned, so the delete finds the VM (gcloud killed half-way through a create could leave a VM that appears after the
  delete has looked). The VM also deletes itself 45 minutes after it starts (`--max-run-duration`), in case your Mac
  goes away. Only a list that shows the VM gone lets the run say "nothing from this check is left running"; otherwise
  its last lines give `--cleanup` and the exact `gcloud compute instances delete` command. `--cleanup` finds leftovers
  by their label (role=check-b) and deletes only VMs named `aster-check-b-*` in a London zone; any other check-b VM gets
  its delete command instead.
- **Options:** `--date YYYY-MM-DD` (default: 14 days from today); `--mode headless|headed|both` (default headless, as
  OpenClaw runs Chrome; headed is a real Chrome window on a virtual display); `--standard` (no spot VM; spot falls
  back to standard by itself); `--zone europe-west2-a|b|c`; `--allow-new-ssh-key` (above).
- **Exit status:** 0 the check ran (read the summary), 1 it could not finish, 2 a wrong option, 3 the Aster project
  was named, 4 a VM may still exist (the last lines say how to delete it), 129, 130 or 143 it was stopped (the VM is
  deleted first).
- **It never** signs in anywhere, clicks anything but a cookie page's "Reject all", solves a CAPTCHA or hides that
  Chrome is automated. A challenge page is an answer, not a failure: it says whether live fares (J2) can rely on the
  machine's own Chrome or need a fallback (PLAN P6, P12).
- Later, the machine's own `aster-bridge selftest --sites` repeats the check on the real VM (design §6.7).

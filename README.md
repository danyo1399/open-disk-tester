# Open Disk Tester

A native macOS app (SwiftUI) and command-line tool for checking that a drive is healthy. It reads every
diagnostic macOS can reach and runs exhaustive read/write verification tests on:

- **Internal drives** — Apple Silicon / NVMe SSDs, SATA SSDs and hard disks
- **External drives** — USB, Thunderbolt, SD cards, USB flash drives
- **Network drives** — mounted SMB, AFP, NFS and WebDAV shares
- **Disk images** — mounted `.dmg` / sparse images

Any test can run once, for N passes, for a set time, or **repeat until it fails or you stop it**
(burn-in mode). While a test runs the Mac doesn't go to sleep.

| Test in progress | Result (2-pass run) |
| --- | --- |
| ![Running](docs/screenshots/3-test-running.png) | ![Finished](docs/screenshots/4-test-finished.png) |
| ![Test setup](docs/screenshots/2-test-setup.png) | ![Health](docs/screenshots/1-health.png) |

*These screenshots come from CI on a virtual Mac. Real hardware also shows SMART/NVMe data.*

## Diagnostics

| Source | Drives | What you get |
| --- | --- | --- |
| IOKit NVMe SMART | internal NVMe / Apple SSDs | critical warnings, spare capacity, wear (% used), media errors, unsafe shutdowns, temperatures, power-on hours, data read/written |
| IOKit ATA SMART | SATA drives | full attribute table with thresholds (reallocated, pending and uncorrectable sectors, CRC errors, …) |
| `smartctl` (optional, `brew install smartmontools`) | some USB enclosures with SAT pass-through, and anything IOKit can't read | SMART attributes and health |
| `diskutil` | all local disks | SMART status (Verified / Failing / Not supported) |
| IOBlockStorageDriver statistics | all local disks, **including USB drives without SMART** | read/write errors and retries recorded by macOS, I/O latency |
| `smbutil statshares`, `nfsstat`, latency probe | network shares | protocol version, signing/encryption, server, round-trip latency |

The app grades every drive Good / Caution / Bad and explains why.

## Tests

| Test | Needs | What it detects |
| --- | --- | --- |
| **Capacity & data integrity** (fill + verify) | a writable volume or folder | Fills free space (configurable up to 100%) with *address-stamped* pseudo-random data, flushes it to stable storage, and reads every byte back with the OS cache bypassed (`F_NOCACHE`). It catches bit flips, **fake capacity** (counterfeit flash that wraps writes around), misdirected writes, lost writes and truncated files. It also plots sequential throughput across the drive, which shows SLC-cache exhaustion and throttling. |
| **Random I/O stress** | volume | Several threads issue random reads and writes at once. Every block carries a write generation, so each read is checked against the latest write; a final pass after a full flush re-checks every block. Reports IOPS and p50/p99/max latency, and finds stalls. |
| **File-system metadata stress** | volume | Creates, writes, fsyncs, stats, renames across directories, lists, reads back and deletes thousands of small files. This is the main test for network shares. |
| **Flush / sync durability** | volume | Repeated write + `F_FULLFSYNC`, with latency percentiles and verification. It flags drives or enclosures that ignore cache-flush requests. |
| **Full surface read scan** | admin password | Reads every sector of the raw device (`/dev/rdiskN`). It retries failures, narrows them down to individual unreadable LBAs, flags slow regions and draws a surface map. Non-destructive. |
| **Destructive surface write test** | admin password + typed confirmation | Writes the classic badblocks patterns (0xAA, 0x55, 0xFF, 0x00) and an address-stamped random pass over the **whole device**, verifying each one. Erases the drive. Refused on the startup disk. |

Between passes the tester takes SMART and IOKit snapshots. A pass fails if reallocated or pending sectors
grow, if NVMe media errors increase, or if macOS logs new I/O errors or retries during the test.

Every pass uses a new random seed, so data left over from an earlier pass can't be mistaken for a correct read.

Built-in profiles:

| Profile | What it runs |
| --- | --- |
| Quick | 2 GiB of data, a few minutes |
| Standard | half the free space, up to 128 GiB |
| Exhaustive | all free space, long random stress, plus a full surface read for local drives |
| Burn-in | exhaustive, repeated until it fails or you stop it |

## Building

Requirements: macOS 13 or later, Xcode 15 or later (or Swift 5.9+ command-line tools).

```bash
scripts/build-app.sh                 # → build/Open Disk Tester.app (ad-hoc signed)
open "build/Open Disk Tester.app"
```

You can also run it straight from SwiftPM while developing (`swift run OpenDiskTester`), or open
`Package.swift` in Xcode. To build a universal binary, set `UNIVERSAL=1`. To sign with your own
certificate, set `SIGN_IDENTITY`.

Surface tests need root to open `/dev/rdiskN`. The app runs its bundled `drivetester` helper through
the standard macOS administrator prompt, and the helper streams progress back to the app. The helper
stops on its own if the app quits or crashes. No privileged daemon is installed.

## Releases

Releases are published by [`.github/workflows/release.yml`](.github/workflows/release.yml) when you
push a version tag that points at a commit on `main`:

```bash
git checkout main && git pull
git tag v1.0.0
git push origin v1.0.0
```

The workflow runs the tests, builds a universal (Apple silicon + Intel) app with
`scripts/package-release.sh`, smoke-tests it and publishes a GitHub Release for the tag with:

- `OpenDiskTester-<version>.dmg` — drag-to-Applications disk image
- `OpenDiskTester-<version>-macOS.zip` — the zipped app
- `SHA256SUMS.txt`

The version comes from the tag name: `v1.2.0` → `1.2.0`. Tags with a suffix, such as `v1.3.0-beta.1`,
are published as pre-releases. A release is refused if the tag isn't in `vMAJOR.MINOR.PATCH` form, if
the tagged commit isn't on `main`, or if a release for that tag already exists. Merging to `main`
alone doesn't publish anything.

**Signing and notarization (optional).** Without extra setup, releases are ad-hoc signed and users open
the app once with right-click → Open. To ship a Developer ID–signed, notarized build, add these
repository secrets:

| Secret | Value |
| --- | --- |
| `MACOS_CERTIFICATE` | `base64 -i DeveloperID.p12` of your *Developer ID Application* certificate |
| `MACOS_CERTIFICATE_PASSWORD` | the .p12 password |
| `MACOS_SIGN_IDENTITY` | e.g. `Developer ID Application: Jane Doe (ABCDE12345)` |
| `NOTARY_APPLE_ID`, `NOTARY_TEAM_ID`, `NOTARY_PASSWORD` | Apple ID, team ID and an app-specific password |

Branch CI runs the same packaging script as a dry run, so a broken release build is caught before it
reaches `main`.

## Command line

The `drivetester` tool is inside the app bundle (`Contents/MacOS/drivetester`) and runs on its own:

```bash
drivetester list                                   # internal, external, network drives
drivetester info disk4                             # SMART / NVMe health, I/O error counters
drivetester test /Volumes/USB --profile quick
drivetester test disk4 --profile exhaustive --loop   # until failure or Ctrl-C
drivetester test /Volumes/NAS --duration 12h --report nas.json
sudo drivetester test disk4 --tests surface-read
sudo drivetester test disk4 --tests surface-write --patterns full --confirm-erase disk4   # ERASES disk4
```

Exit status: 0 = passed, 1 = failed, 3 = stopped before a full pass, 2 = setup error.

## How it is verified

On every push, CI (GitHub Actions, macOS 15 on Apple silicon, plus Linux for the portable core) runs:

- **Unit and fault-injection tests.** Injected bit flips, fake-capacity address aliasing, silently dropped
  writes, read errors and unreadable sectors must all be detected and reported at the right offset or LBA.
  Loop mode must stop at the first failing pass, and stopping must be prompt.
- **Helper integration tests.** These run the real `drivetester helper` through the same session-file
  protocol the app uses for privileged runs.
- **End-to-end tests on real devices.** These cover drive discovery and diagnostics, a file-level test,
  a root raw-device surface scan of the boot disk, and file tests plus a 5-pattern destructive surface
  write on an attached disk image. They also cover discovery and every file-level test on a loopback
  NFS network share.
- **A GUI run.** The app is launched in `--snapshot` mode. It renders every screen and runs a 2-pass test
  through the app's own session model. The packaged app, the JSON reports and the screenshots are
  uploaded as a build artifact.

## Notes and limits

- USB enclosures usually block SMART pass-through on macOS. For those drives, the IOKit error counters
  and the full surface and fill tests are the reliable signal.
- Network shares have no SMART data. The file-level tests check the whole path: the server's disks,
  the network and the protocol. Client-side caching on some network file systems can't always be
  bypassed; the report says when this happened.
- On the startup disk, file-level tests write to the free space on the Data volume, and they always
  keep a reserve free (512 MiB by default).
- Test files live in a `.OpenDiskTester-<id>` folder and are deleted when the test ends or is stopped.
  Leftovers from a crash are removed at the start of the next run.

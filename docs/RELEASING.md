# Releasing Shepherd

How a Shepherd release is made: a Developer-ID-signed, notarized DMG on GitHub Releases, an
appcast Sparkle reads from that same release, and a Homebrew cask that points at it
([ADR 0010](adr/0010-distribution-dmg-homebrew.md)).

Everything is already committed and wired up, and it has been exercised: v1.0.0 through v1.4.0 are
on GitHub Releases, each Developer-ID-signed, notarized, and fed through Sparkle
(`gh release list`). The certificate and the signing key are personal to the maintainer, so they are
not in the repository — what follows is the one-time setup that produced them, kept here for a new
maintainer taking over releases, or for rebuilding a runner from scratch.

Without those secrets (a source build, a fork, or a runner that has not been set up yet):

- the app builds and runs normally,
- "Check for Updates…" is disabled, and Settings → Account says in one line why,
- `.github/workflows/release.yml` refuses to run and names the missing secrets,
- `Scripts/release.sh` refuses to run and names the missing environment variables.

Nothing in the app or in CI breaks in the meantime. [§ One-time setup](#one-time-setup) is the
list of things to do once; [§ Making a release](#making-a-release) is what happens every time
afterwards.

The iPhone companion is released on its own, through TestFlight:
[§ Shepherd for iPhone](#shepherd-for-iphone-testflight).

---

## One-time setup

Six steps, already done once for this repository — this section exists for a new maintainer taking
over releases, or for setting up a runner from scratch, not because anything here is missing today.
Steps 1–2 need an Apple Developer Program membership; steps 3–6 do not. Step 5's public key is
already committed, at `project.yml:150`. Step 3's private key is the one that must never be
regenerated while installs of an earlier version exist — see the warning under it — so a new
maintainer inherits it from wherever it is kept (a password manager), rather than running
`generate_keys` again.

### 1. Developer ID Application certificate

Requires an [Apple Developer Program](https://developer.apple.com/programs/) membership.
Shepherd is distributed outside the App Store, so the certificate type is **Developer ID
Application** — not "Apple Development" and not "Mac App Distribution".

The short path:

```sh
# Xcode → Settings… → Accounts → (your Apple ID) → Manage Certificates… → + →
#   "Developer ID Application"
```

Then confirm the Mac can see it, and copy the full name of the identity:

```sh
security find-identity -v -p codesigning
#   1) 0A1B… "Developer ID Application: Jane Doe (AB12CD34EF)"
```

`Developer ID Application: Jane Doe (AB12CD34EF)` — the whole string, quotes excluded — is the
value of `CODESIGN_IDENTITY`. `AB12CD34EF` is the team id.

Then export it, certificate **and** private key together, for the release workflow to use:

```sh
# Keychain Access → login → My Certificates → select the certificate AND the key under it
#   (⌘-click both) → right-click → Export 2 items… → Personal Information Exchange (.p12)
base64 -i devid.p12 | pbcopy   # → MACOS_DEVID_CERT_P12_BASE64 in Infisical
rm -P devid.p12
```

> Export **both rows**. A `.p12` holding only the certificate, or only the key, imports without
> complaint and then yields no usable identity — `Scripts/ci-signing-setup.sh` catches that in
> two seconds and says so, rather than letting it surface as `errSecInternalComponent` after a
> twenty-minute build.

> **The runner keeps no signing material.** An earlier version of this document asked you to
> install the certificate in the runner's login keychain; that does not work. A runner installed
> with `svc.sh` is a LaunchAgent, so it runs in its user's Aqua session, while an
> `unlock-keychain` typed over SSH unlocks the keychain for the SSH session only — the runner's
> session still sees it locked and every `codesign` dies with `errSecInternalComponent`. The
> release job therefore builds its own keychain from the `.p12` above and deletes it afterwards
> (`Scripts/ci-signing-setup.sh`). A new runner needs Xcode and nothing else.

### 2. Notarization credentials

Apple notarizes the DMG. `notarytool` needs credentials, and there are two kinds — get both,
because they are used in different places.

**On your own Mac** (an app-specific password, stored once in the Keychain):

```sh
# Create an app-specific password at https://account.apple.com → Sign-In and Security
xcrun notarytool store-credentials "shepherd-notary" \
  --apple-id "you@example.com" \
  --team-id "AB12CD34EF" \
  --password "abcd-efgh-ijkl-mnop"
```

`shepherd-notary` is then the value of `NOTARY_KEYCHAIN_PROFILE` for local runs.

**For CI** (an App Store Connect API key — no Apple ID, no 2FA prompt):

1. <https://appstoreconnect.apple.com> → Users and Access → Integrations → App Store Connect
   API → **Team Keys** → +
2. Access: **Developer** is enough for notarization.
3. Download `AuthKey_XXXXXXXXXX.p8`. **Apple lets you download it exactly once.**
4. Note the **Key ID** (`XXXXXXXXXX`) and the **Issuer ID** (a UUID, shown above the key list).

### 3. Sparkle signing keys

Sparkle verifies every update with an ed25519 signature. The private half signs releases; the
public half is baked into the app.

The tools ship with Sparkle. After one Release build they are in the derived-data tree:

```sh
xcodegen generate
xcodebuild -project Shepherd.xcodeproj -scheme Shepherd -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath .build/release \
  CODE_SIGNING_ALLOWED=NO build
SPARKLE_BIN=$(dirname "$(find .build/release/SourcePackages/artifacts -name generate_keys | head -1)")
echo "$SPARKLE_BIN"
```

(Alternatively, download `Sparkle-2.10.0.tar.xz` from
<https://github.com/sparkle-project/Sparkle/releases> and use its `bin/` directory.)

Generate the key pair. It is stored in your **login Keychain**, as an item named
"Private key for signing Sparkle updates":

```sh
"$SPARKLE_BIN/generate_keys"
```

It prints the public key. Paste that value into `project.yml`, replacing the placeholder:

```yaml
        SUPublicEDKey: REPLACE_WITH_SUPublicEDKey_FROM_generate_keys   # ← replace this line
```

Print it again at any later time with `"$SPARKLE_BIN/generate_keys" -p`.

Export the private key once, for the GitHub secret, and then destroy the file:

```sh
"$SPARKLE_BIN/generate_keys" -x sparkle-private-key.txt
cat sparkle-private-key.txt     # → the value of the SPARKLE_PRIVATE_KEY secret
rm -P sparkle-private-key.txt
```

> **Back up the private key** (a password manager is the right place). Losing it means no
> existing installation can ever be updated again: a new key means a new `SUPublicEDKey`, and an
> installed app only trusts the key it was built with. There is no recovery path, by design.
>
> `sparkle-private-key*.txt` and `*.p8` are in `.gitignore` as a safety net, but the right place
> for both is outside the working tree.

### 4. GitHub secrets

Settings → Secrets and variables → Actions → New repository secret.

| Secret | Value | Required |
| --- | --- | --- |
| `MACOS_DEVID_CERT_P12_BASE64` | the base64 from step 1 | yes |
| `MACOS_DEVID_CERT_PASSWORD` | the password that `.p12` was exported with | yes |
| `SPARKLE_PRIVATE_KEY` | the contents of `sparkle-private-key.txt` (step 3) | yes |
| `NOTARY_API_KEY_ID` | the Key ID, e.g. `X1Y2Z3W4V5` (step 2) | yes |
| `NOTARY_API_ISSUER_ID` | the Issuer UUID (step 2) | yes |
| `NOTARY_API_KEY_P8` | the **entire** contents of `AuthKey_XXXXXXXXXX.p8`, including the `-----BEGIN PRIVATE KEY-----` and `-----END PRIVATE KEY-----` lines (step 2) | yes |

The workflow's first step checks all six and aborts with the names of the missing ones before
anything is built.

These are edited in Infisical, not here: its GitHub sync writes them into this repository's
Actions secrets, so the workflow reads them like any other secret and there is no fetch inside
the job to fail.

There is deliberately no `CODESIGN_IDENTITY` and no `DEVELOPMENT_TEAM`. The signing identity is
resolved on the runner, as the certificate's SHA-1, from the keychain the job just built — a
name has to be matched against a search list, and a team has to be matched against a
certificate, and both of those matches have their own ways to fail. A hash has none.

### 5. Commit the public key

`SUPublicEDKey` is the one value from this setup that belongs in the repository — it is public by
definition. Commit it on its own:

```sh
git add project.yml && git commit -m "chore(release): add the Sparkle public key"
```

### 6. Homebrew tap

Create a repository named **`homebrew-tap`** under the `schnaq` account (the `homebrew-` prefix
is what makes `brew tap schnaq/tap` work), then:

```sh
git clone https://github.com/schnaq/homebrew-tap.git && cd homebrew-tap
mkdir -p Casks
cp /path/to/shepherd/Scripts/homebrew/shepherd.rb Casks/shepherd.rb
# fill in version + sha256 (see § Making a release, step 5)
brew audit --cask --online Casks/shepherd.rb
git add Casks/shepherd.rb && git commit -m "shepherd 0.1.0" && git push
```

Users then install with:

```sh
brew install --cask schnaq/tap/shepherd
```

Submitting to `homebrew/homebrew-cask` itself (which is what makes plain
`brew install --cask shepherd` work) requires a project with a release history and some
visibility; the own tap is the right first step and stays valid afterwards.

---

## Making a release

1. **Bump the version** in `project.yml`. Both keys, always:

   ```yaml
           CFBundleShortVersionString: "0.2.0"   # what humans see
           CFBundleVersion: "2"                  # what Sparkle compares — must only ever go up
   ```

   `Scripts/release.sh` aborts if `CFBundleVersion` is not higher than every build number the
   published appcast already lists, and if the tag disagrees with
   `CFBundleShortVersionString`. Those two guards are the reason a bad version is a failed
   release rather than a silent one.

2. **Check the dependency notices.** If a dependency was added, removed or bumped since the last
   release, update [`NOTICES.md`](../NOTICES.md).

3. **Tag and push.**

   ```sh
   git commit -am "chore(release): 0.2.0"
   git tag v0.2.0
   git push origin main --tags
   ```

   That starts `.github/workflows/release.yml`, which builds and tests the diff-viewer bundle,
   generates the project, runs the ShepherdKit and app test suites (a tag push does not trigger
   `ci.yml`, so the release runs them itself), then `Scripts/release.sh`, and publishes a GitHub
   release with three assets:

   | Asset | What it is |
   | --- | --- |
   | `Shepherd-0.2.0.dmg` | notarized and stapled, and so is the `.app` inside it; what humans download and what the cask installs |
   | `Shepherd-0.2.0.zip` | the same stapled `.app`, zipped |
   | `appcast.xml` | the Sparkle feed, with this release prepended |

   To re-run a release whose *upload* failed without moving the tag, use Actions → Release → Run
   workflow and type the version.

4. **Verify** — a minute, and it catches everything that matters:

   ```sh
   gh release download v0.2.0 -p 'Shepherd-*.dmg'
   xcrun stapler validate Shepherd-0.2.0.dmg
   spctl --assess -vv --type open --context context:primary-signature Shepherd-0.2.0.dmg
   curl -fsSL https://github.com/schnaq/shepherd/releases/latest/download/appcast.xml | head -20

   # And the app *inside* the DMG, which is the copy Sparkle installs and the copy
   # anyone who drags it to /Applications ends up with. 1.0.0 shipped without a ticket
   # here — it passed Gatekeeper only because the Mac could reach Apple.
   hdiutil attach -nobrowse -readonly -mountpoint /tmp/shepherd-check Shepherd-0.2.0.dmg
   xcrun stapler validate /tmp/shepherd-check/Shepherd.app
   hdiutil detach /tmp/shepherd-check
   ```

   The release takes **two** notarization round trips, not one: the app is submitted and stapled
   before the DMG is built, then the DMG is submitted and stapled. A ticket is issued against one
   artefact's hash and cannot be moved to another, so there is no arrangement that gets both with
   a single submission. It roughly doubles the waiting, which is the slowest part of the run.

   The last command is the app's actual feed URL. If it does not return this release's item, the
   release is a draft or a prerelease — GitHub's `latest` only follows published, non-prerelease
   releases, and the in-app updater will not see it.

5. **Update the Homebrew cask** in `schnaq/homebrew-tap`:

   ```sh
   shasum -a 256 Shepherd-0.2.0.dmg
   # → paste version + sha256 into Casks/shepherd.rb, commit, push
   ```

6. **Smoke-test the update path** once per release cycle, on a Mac other than the build machine:
   install the *previous* release, then Shepherd → Check for Updates…. This is the only test that
   exercises the signature, the feed and the installer together.

---

## The feed URL

The app's `SUFeedURL` is:

```
https://github.com/schnaq/shepherd/releases/latest/download/appcast.xml
```

`releases/latest/download/<asset>` is a permanent GitHub URL that redirects to the newest
published, non-prerelease release's asset of that name. So publishing the release *is*
publishing the feed: there is no second host, no `gh-pages` branch, and no commit that has to
land after the tag for updates to start flowing. Two consequences worth knowing:

- **A draft or prerelease release does not update the feed.** That is usually what you want, and
  the workflow warns when it made a draft.
- **The appcast is extended, not regenerated.** `Scripts/release.sh` downloads the currently
  published feed and prepends the new item, keeping the last ten. The only copy of the release
  history is the one that is online — so if a run reports "No published appcast found … starting
  a new feed" for anything but the very first release, stop and find out why before publishing.

---

## The PostHog project key

`POSTHOG_TOKEN` is a GitHub Actions secret (synced from Infisical) holding the *public* write key
of the PostHog EU project behind [ADR 0036](adr/0036-usage-telemetry.md). `Scripts/release.sh`
writes it into the built bundle's `Info.plist` as `SHPostHogProjectKey` immediately after the build
and immediately **before** signing — the signature covers `Info.plist`, so a value written
afterwards would break it.

`project.yml` keeps an empty placeholder, so every build that is not a release — yours, CI's, a
fork's — has no key. An empty key is not a misconfiguration but a state the app is written for:
`AppConfig.postHogProjectKey` answers `nil`, `UsageTelemetry` is never constructed, and there is no
queue, no timer and no request. That is also why the first-run notice never appears while
developing; to exercise it, set `SHPostHogProjectKey` in `project.yml` temporarily and revert
before committing.

A run without the secret therefore **warns and continues** rather than failing. It is not a
confidential value: it ships inside every binary and `strings` will find it, which is why the
numbers it produces are indicators rather than bookkeeping. Rotating it is a PostHog project
setting plus a new secret; old builds simply stop reporting.

---

## Running the pipeline locally

The whole script runs on a maintainer's Mac, which is how it is debugged:

```sh
export CODESIGN_IDENTITY="Developer ID Application: Jane Doe (AB12CD34EF)"
export NOTARY_KEYCHAIN_PROFILE="shepherd-notary"
export SPARKLE_PRIVATE_KEY="$(cat ~/secure/sparkle-private-key.txt)"
./Scripts/release.sh
```

Useful variations — the full list is in the header of `Scripts/release.sh`:

```sh
SKIP_NOTARIZATION=1 ./Scripts/release.sh   # sign and package, skip the trip to Apple
ALLOW_UNSIGNED=1    ./Scripts/release.sh   # no identity, no keys, no notarization at all
```

**`ALLOW_UNSIGNED=1` is the one to run without the maintainer's credentials in hand** — on a fork, on
a fresh runner before step 1–2 are done, or just to check the pipeline itself. It exercises every
step of the pipeline — build, DMG, ZIP, appcast — with no Apple account and with the
`SUPublicEDKey` placeholder still in place, and it prints loud warnings that the artefacts must not
be published. It is the way to find out that the pipeline works before spending money on a
membership.

---

## Bumping Sparkle

Sparkle is pinned to an exact version in `project.yml` (`packages: Sparkle: exactVersion:`),
because the generated `Shepherd.xcodeproj` — and with it `Package.resolved` — is gitignored, so a
version *range* could resolve differently on two machines building the same commit.

To bump: change `exactVersion`, run `xcodegen generate`, build, and update Sparkle's version in
[`NOTICES.md`](../NOTICES.md). A Sparkle major-version bump is an API change and needs a look at
`Shepherd/Support/UpdateController.swift`.

---

## Shepherd for iPhone (TestFlight)

The iPhone companion (ADR 0044, target `ShepherdPhone`, bundle id `com.schnaq.shepherd.ios`) is
released by a different route than the Mac app: Apple distributes it, so there is no DMG, no
notarization, no appcast and no tag of its own. It has its own version — `MARKETING_VERSION` on the
`ShepherdPhone` target in `project.yml`, bumped by hand — and its build numbers are UTC timestamps
(`yyDDDHHMM`), so they always go up without anyone keeping count. v1 goes to **internal testers
only**: members of the App Store Connect team, with no Beta App Review.

### One-time setup (by hand, once)

1. **An Apple account Xcode can sign with.** Either:
   - sign in to Xcode on the Mac that uploads (Xcode → Settings… → Accounts → +) with an Apple
     account that is in team `L99L6DPKC7` with the *Admin* role. Xcode then
     registers the App ID, creates the App Store profile and signs with a cloud-managed
     distribution certificate on the first upload; nothing has to be made by hand. Or
   - create an App Store Connect API key with the **Admin** role (App Store Connect → Users and
     Access → Integrations → App Store Connect API → +) and keep the `AuthKey_XXXXXXXX.p8` file
     outside the working tree. The notarization key from step 2 above will *not* do: it has the
     Developer role, and automatic signing has to create a distribution certificate, which only
     Admin may. Note the Key ID and the issuer UUID (the same issuer as `NOTARY_API_ISSUER_ID`).
2. **The App Store Connect app record.** App Store Connect → Apps → + → New App: platform iOS,
   bundle id `com.schnaq.shepherd.ios` (register it under Certificates, Identifiers & Profiles
   first if the picker does not offer it), SKU e.g. `shepherd-ios`. The name has to be unique on
   the store and *Shepherd* may be taken — a fallback such as "Shepherd – PR Review" changes only
   the store listing; the home screen still says Shepherd. **The bundle id cannot change once
   this record exists.**
3. **An internal tester group.** App Store Connect → the app → TestFlight → Internal Testing → +,
   add the team members who should get builds, and switch on automatic distribution so each
   processed build reaches them without a click.

4. **The workflow's secrets.** `.github/workflows/testflight.yml` signs with the team's Apple
   Distribution certificate and an App Store profile, so its API key needs no Admin role. Like the
   Mac's secrets they are edited in Infisical, never here:

   | Secret | Value |
   | --- | --- |
   | `IOS_DIST_CERT_P12_BASE64` | base64 of the Apple Distribution `.p12`, certificate **and** key |
   | `IOS_DIST_CERT_PASSWORD` | the password that `.p12` was exported with |
   | `IOS_PROFILE_APP_BASE64` | base64 of the App Store profile "Shepherd iOS App Store" for `com.schnaq.shepherd.ios`, made with that certificate |
   | `ASC_KEY_ID`, `ASC_ISSUER_ID` | the App Store Connect API key's Key ID and issuer UUID |
   | `ASC_KEY_P8_BASE64` | base64 of its `AuthKey_XXXXXXXXXX.p8` |

   Certificate and profile expire after a year. Renewing the certificate means making the profile
   again; the workflow checks that the two belong together before it builds anything.

### Uploading a build

**From GitHub** — Actions → TestFlight → *Run workflow* on `main`, in a browser or the GitHub app
on a phone, or:

```bash
gh workflow run testflight.yml
```

A successful Mac release starts it as well, on the released commit, so testers never review with
older rules than the Mac has. TestFlight builds expire after 90 days; a run without any change
renews them.

**From a Mac**:

```bash
mise run testflight          # or: Scripts/testflight.sh
```

With an API key instead of the Xcode account:

```bash
ASC_API_KEY_PATH=~/.appstoreconnect/AuthKey_XXXXXXXX.p8 \
ASC_API_KEY_ID=XXXXXXXX ASC_API_ISSUER_ID=<issuer uuid> \
  Scripts/testflight.sh
```

With a key that may make profiles but not cloud-managed certificates (what the workflow does, and
what made the first upload on 2026-10-20) — the team key and the team's Apple Distribution
certificate, the values behind the secrets above — name an installed App Store profile instead. The certificate (`.p12`) has to
be in a keychain on the search list, and the profile, "Shepherd iOS App Store" (`IOS_APP_STORE`,
bound to that certificate), was created once through the App Store Connect API and sits in
`~/Library/Developer/Xcode/UserData/Provisioning Profiles`:

```bash
PROVISIONING_PROFILE="Shepherd iOS App Store" \
ASC_API_KEY_PATH=… ASC_API_KEY_ID=… ASC_API_ISSUER_ID=… \
  Scripts/testflight.sh
```

The archive is then built unsigned — a profile named on the command line reaches the Swift
package targets too, and they refuse it — and the export signs the app with the profile.

The script regenerates the project, archives the Release build, refuses to continue if the binary
imports a cipher (see below), and uploads through `ShepherdPhone/Support/ExportOptions.plist`. The
build appears in App Store Connect → TestFlight once Apple has processed it, usually within the
hour, and the internal group gets it from there.

`ALLOW_UNSIGNED=1 Scripts/testflight.sh` archives without signing, runs the same guard and stops —
the way to prove the pipeline on a machine with no Apple account.

### Export compliance

`ITSAppUsesNonExemptEncryption` is `NO` in `project.yml`, so App Store Connect asks no encryption
question per build. That is true because the app uses only the system's encryption (HTTPS, the
Keychain); the CryptoKit it links is SHA-256 and HMAC, which are exempt. The Mac's settings sync
(AES-GCM, PBKDF2) is exactly what must never reach the phone, and
`Scripts/check-phone-encryption.sh` enforces it — before every upload and in CI's `ios` job. If it
fails, decide the export-compliance answer again before changing anything else.

### iPhone troubleshooting

| Symptom | Cause |
| --- | --- |
| `No Accounts` / `No profiles for 'com.schnaq.shepherd.ios' were found` | No Apple account in Xcode and no `ASC_API_KEY_PATH`. Step 1. |
| `A non-HTTP 200 response was received (401)` | The API key, Key ID or issuer is wrong, or the key was revoked. |
| A permission error about cloud-managed certificates | The API key has the Developer role. Step 1 needs Admin. |
| `No suitable application records were found` | Step 2 has not been done, or the record has a different bundle id. |
| `The bundle version must be higher than the previously uploaded version` | Two uploads in the same minute, or a hand-set `BUILD_NUMBER` lower than the last one. |
| The workflow says the profile does not contain the certificate | The certificate was renewed and the profile was not. Make it again with the new certificate and update `IOS_PROFILE_APP_BASE64`. |
| `No valid Apple Distribution identity` | The `.p12` lacks its key, has expired, or Apple issued it from an intermediate newer than those in `Scripts/certs/`; add that one from <https://www.apple.com/certificateauthority/>. |
| `ITMS-90704` (missing icon) or `ITMS-91053` (missing API declaration) | `ShepherdPhone/Resources/AppIcon.icon` or `PrivacyInfo.xcprivacy` did not reach the bundle, or shared code started using another required-reason API (e.g. `systemUptime`); declare it in the manifest. |

---

## Troubleshooting

| Symptom | Cause |
| --- | --- |
| `errSecInternalComponent` from `codesign` | The build machine's login keychain is locked, or the Developer ID certificate is in a different keychain. Unlock it: `security unlock-keychain ~/Library/Keychains/login.keychain-db`. |
| `SUPublicEDKey in project.yml is still the placeholder` | [Step 3](#3-sparkle-signing-keys) has not been done, or the public key was pasted with a line break in it. |
| `Could not find Sparkle's sign_update` | The Release build did not run, or derived data was cleaned between build and signing. Set `SPARKLE_BIN_DIR` to Sparkle's `bin` directory. |
| Notarization returns `Invalid` | `xcrun notarytool log <submission-id> --keychain-profile shepherd-notary` names the exact file and reason. Almost always a nested binary without hardened runtime or without a secure timestamp. |
| "Check for Updates…" is greyed out in a release build | The shipped `Info.plist` has no usable `SUPublicEDKey` or no `SUFeedURL`. Settings → Account states which. |
| The app finds no update although the release is published | The release is a prerelease or a draft, `appcast.xml` was not attached to it, or `CFBundleVersion` was not raised. |
| `The signature sign_update just produced does not verify` | `SPARKLE_PRIVATE_KEY` is truncated — a copy-paste that lost characters, or a secret stored with surrounding quotes. |
| `'1.2.0-beta' is not a version` | The workflow accepts digits and dots only. Prerelease versions are deliberately unsupported: `releases/latest` skips prereleases, so a `-beta` release could never reach the feed anyway. Ship betas as an unlisted DMG built locally with `SKIP_NOTARIZATION` unset and no appcast entry. |

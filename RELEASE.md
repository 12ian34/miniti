# Release Process

Current availability, confirmed 2026-12-04: Mac and iOS 3.11.0 build 167 are public. iOS was released automatically on 2026-11-17 at 20:27:29 UTC; App Store Connect and the UK/US listings confirm availability. Both signed-device smoke checks passed and Ian waived the remaining manual owner QA. Subscription ownership is still in device mode, confirmed by a read-only production check on 2026-12-04. The [3.11.0 remaining rollout work](docs/releases/3.11.0.md#remaining-rollout-work) owns the ownership switch and observation follow-ups. Ian authorized 3.12.0 build 171 publication on 5 December after local testing; the current execution record is the [3.12.0 checklist](docs/releases/3.12.0.md#publication-5-december-2026). Account and registry rollout remain separate.

Authoritative 10-step runbook for shipping Miniti. For repo context, start with [AGENTS.md](AGENTS.md). For distribution detail, see [docs/reference/distribution.md](docs/reference/distribution.md). For per-lane detail, see [fastlane/RUNBOOK.md](fastlane/RUNBOOK.md).

## Before you start

- Clean `git status` (or only the release-related bumps are staged).
- `security find-identity -v -p codesigning` shows `Developer ID Application: ... (9AUR5U5KTF)`.
- `which sign_update` returns a path. If not, symlink the Sparkle tool:
  ```sh
  ln -sf ~/Library/Developer/Xcode/DerivedData/Miniti-*/SourcePackages/artifacts/sparkle/Sparkle/bin/sign_update /opt/homebrew/bin/sign_update
  ln -sf ~/Library/Developer/Xcode/DerivedData/Miniti-*/SourcePackages/artifacts/sparkle/Sparkle/bin/generate_keys /opt/homebrew/bin/generate_keys
  ```
- `.env` at repo root has `APP_STORE_CONNECT_KEY_ID`, `APP_STORE_CONNECT_ISSUER_ID`, `APP_STORE_CONNECT_API_KEY`.

## Release in progress: 3.12.0 build 171

Automatic defaults to cloud transcription; local transcription remains unchanged. Mac and iOS availability must be verified independently before advancing public version metadata.

## Previous release: 3.11.0 build 167

Mac and iOS 3.11.0 are public. The [3.11.0 checklist](docs/releases/3.11.0.md#publication-2026-11-17) records verified signed bytes, deployment and the accepted manual-QA limits. The iOS availability follow-through was resumed on 2026-12-04 after confirming Apple’s 2026-11-17 release. Ian requested current public release copy on 2026-11-17: the 3.11.0 changelog describes available behavior; the iOS pending marker is now cleared. Ownership claims wait for the separately authorized switch; this supersedes CL-1’s delayed-entry rule.

## Previous release: 3.10.0

Mac and iOS build 166 are public. The iOS availability follow-through, including `IOS_LATEST_VERSION` and public copy, is complete. The [3.10.0 checklist](docs/releases/3.10.0.md) owns its release evidence.

## Historical release: 3.9.0

Mac 3.9.0 build 165 is public from 2026-11-10: GitHub release asset, website redirects and Sparkle feed verified byte-for-byte (181,922,423 bytes), `MACOS_LATEST_VERSION` 3.9.0. iOS 3.9.0 build 165 was approved and released automatically on 2026-11-11 (App Store lookup, 18:35 UTC); `IOS_LATEST_VERSION` 3.9.0. The [3.9.0 checklist](docs/releases/3.9.0.md) owns scope, evidence and review dispositions.

- Final source `2c65b010` (plus release-record docs). Full hosted suites pass: Mac 1440 tests / 9 skipped, iOS 1339 / 5 skipped. Backend 911 / 5 skipped and 46/46 disposable storage, types, lint and production build. UI source guard passes.
- Scope: UI1–UI3, device count/name fixes and the S0 subscription-conflict guard, 2026-11-10 field fixes, all of Charlie's 3.8.0 feedback (Mac History page, resizable sidebar, series-based filing, setup guide highlight and single audio choice, two-column Coaching), hideable Mac Home stats and a local Coaching row cache. Account ownership B0–B5 moved to 3.10.0.
- Reviews: Fable 5.2 reviewed the whole candidate, then every later batch; all findings fixed or recorded in the checklist.
- Availability follow-through completed: iOS 3.9.0 reached the App Store and the backend/public copy advanced. Current iOS availability and the pending 3.11.0 follow-through are recorded above.
- Owner checks still open: Sparkle update from 3.8.0 on a real Mac, Home stats hide/restore, History page, sidebar drag, setup audio choice and wide Coaching.

## Previous release: 3.8.0

Mac 3.8.0 build 164 shipped on 2026-11-09 and iOS 3.8.0 build 164 was confirmed live on 2026-11-10. The [3.8.0 checklist](docs/releases/3.8.0.md) keeps its evidence.

<a id="360-release-preparation"></a>
<a id="360-rollout-gates"></a>

## Completed 3.6.0 rollout

Mac build 146 shipped on 2026-10-31; iOS became available on 2026-11-01. The Retina installer and both Luna activation stages are complete. [3.6.0 evidence](docs/releases/3.6.0.md) retains revisions, artifacts, initial default-off sequencing and device waivers. Those earlier rollout instructions are historical, not steps to repeat for 3.7.0. A 3.5.0 downgrade does not understand held webhook rows; resolve them first or use a forward patch.

## Required deployment order for the 3.5.0 contracts

The prerequisite sequence was site purchase-return page, then additive backend, then Apple distribution. It is already satisfied in the [3.5.0 release record](docs/releases/3.5.0.md); detailed QA and its evidence limits remain in the [handoff](docs/releases/monitoring-cloud-purchase-qa.md).

Preserve the deployed purchase-return page, event-ID receipts, deleted-meeting restore support, purchase-status confirmation and Help/Feedback receipt contract while dependent clients remain in use. Do not roll the backend back to a version missing them. Fresh installation or recovery work must restore these prerequisites before distributing clients. Reading this runbook does not authorize deployment or test messages.

## The 10 steps

### 1. Bump version everywhere

Pick a new semver (`X.Y.Z`) and a monotonically-increasing build number (`N`). Every ship needs a new build number, even hotfixes — both Sparkle and App Store Connect compare build numbers, not semver.

Edit:

- `Miniti/Info.plist` — `CFBundleShortVersionString` → `X.Y.Z`, `CFBundleVersion` → `N`.
- `MinitiMobile/Info.plist` — `CFBundleShortVersionString` → `X.Y.Z`.
- `Miniti.xcodeproj/project.pbxproj` — `MARKETING_VERSION = X.Y.Z;` and `CURRENT_PROJECT_VERSION = N;` in every target/configuration, including Testing, Watch and extensions. `CURRENT_PROJECT_VERSION` wins over `Info.plist` at build time; keep them in sync.
- `fastlane/metadata/en-US/release_notes.txt` — user-facing release notes for iOS. Also mirror to `en-GB/release_notes.txt`.
- `CHANGELOG.md` — use `### Unreleased - vX.Y.Z` while preparing the release, then replace `Unreleased` with `YYYY-MM-DD` immediately before shipping.
- `fastlane/metadata/en-US/description.txt` + `en-GB/description.txt` — no version footer since 3.7.0; update when iPhone features change. Uploaded by `fastlane ios release` or `fastlane ios metadata`.
- `../minitidotapp/changelog/index.html` — add the same release, grouped for the public website. Keep it marked unreleased until shipping.
- `../minitidotapp` marketing/LLM/legal copy and `../miniti-docs` — update every affected product fact. App Store release notes stay iOS/iPad-only; do not copy macOS-only bullets into them.

Quick bulk update for MARKETING_VERSION and CURRENT_PROJECT_VERSION (adjust old→new):

```sh
sed -i '' 's/MARKETING_VERSION = OLD_VERSION;/MARKETING_VERSION = NEW_VERSION;/g' Miniti.xcodeproj/project.pbxproj
sed -i '' 's/CURRENT_PROJECT_VERSION = OLD_BUILD;/CURRENT_PROJECT_VERSION = NEW_BUILD;/g' Miniti.xcodeproj/project.pbxproj
```

### 2. Build, sign, notarize, package

The first build on a machine runs `scripts/fetch-nemotron-model.sh` as a build phase (190 MB from HuggingFace, pinned and checksummed, into the gitignored `Miniti/Resources/NemotronDiarizer/`); it needs network once and is a no-op afterwards. `scripts/fetch-nemotron-model.sh --verify` checks the files without downloading. The DMG and the App Store upload are about 190 MB larger than 2.9.x because of it.

```sh
fastlane mac release
```

This runs build → re-sign Sparkle framework (preserving entitlements) → verify entitlements → notarize/staple app → create and Developer ID-sign the DMG → notarize/staple DMG → generate the Sparkle signature from the final bytes. It makes two Apple notarization submissions and normally takes a few minutes.

If it aborts with "app-sandbox entitlement MISSING", the re-sign step stripped entitlements. Do not work around this — investigate. See the v1.24.0 postmortem in `docs/reference/distribution.md`.

### 3. Verify and collect appcast values

```sh
bash scripts/release-info.sh
```

Confirm all sanity checks are `[ok]`; DMG signing, notarization, stapling, and Sparkle signing are release-blocking. Copy the five appcast values for step 5.

### 4. Publish the DMG as a GitHub release asset

Since 2.10.0 the DMG is about 170 MB (bundled Nemotron model). Netlify functions stream a response for at most 30 seconds, which truncates it at about 122 MB, so DMGs are published as release assets on the public app repo and the website's `/dmg/*` and latest-download routes 302 there (`EXTERNAL_DMG_URLS` in `../minitidotapp/netlify/functions/_download.mjs`). The tag must exist first (step 9 creates it; create it early for this step):

```sh
git tag vX.Y.Z
cp miniti.dmg miniti-X.Y.Z.dmg
gh release create vX.Y.Z miniti-X.Y.Z.dmg --title "miniti X.Y.Z for macOS" --notes "macOS X.Y.Z (build N). Notarized Developer ID DMG. Changelog: https://miniti.app/changelog"
rm miniti-X.Y.Z.dmg
```

The asset keeps the local filename, so copy the DMG to `miniti-X.Y.Z.dmg` first. `gh`'s `file#label` form only changes the display label and leaves the download URL at `/miniti.dmg` (2.12.1 shipped that way for a minute and had to be re-uploaded with `gh release delete-asset` + `gh release upload`). The URL can return 404 for about a minute after upload while GitHub's CDN catches up; `release-info.sh` retries are enough.

The enclosure URL for the appcast is `https://github.com/12ian34/miniti/releases/download/vX.Y.Z/miniti-X.Y.Z.dmg`. Add the version to `EXTERNAL_DMG_URLS` and bump `LATEST_DMG_VERSION` on the website. Never attach a Mac DMG to the miniti-linux releases.

Pre-2.10.0 DMGs stay on Netlify Blobs (small enough to stream). The old upload path, kept for reference, from the website repo (`../minitidotapp`):

```sh
netlify blobs:set downloads miniti-X.Y.Z.dmg --input ../miniti/miniti.dmg --force
netlify blobs:set downloads miniti.dmg --input ../miniti/miniti.dmg --force
```

For v1.25.0, run:

```sh
netlify blobs:set downloads miniti-1.25.0.dmg --input ../miniti/miniti.dmg --force; netlify blobs:set downloads miniti.dmg --input ../miniti/miniti.dmg --force
```

Both keys matter: `miniti.dmg` is the "latest" for the marketing site's download button; `miniti-X.Y.Z.dmg` is what Sparkle's appcast enclosure URL points to forever for this version.

Run `bash scripts/release-info.sh` again after upload. The public function response is streamed, so Netlify may omit `Content-Length`; the script falls back to downloading and counting the bytes. Do not switch the website's DMG functions back to classic base64-buffered responses: Netlify's 6 MB buffered limit is effectively about 4.5 MB for binary files and larger DMGs return 502.

### 5. Update backend

Tell the backend agent (or edit `miniti-api` directly):

```
- public/appcast.xml: add new <item> at the top with:
    sparkle:shortVersionString → X.Y.Z
    sparkle:version            → N
    length                     → <bytes from release-info.sh>
    sparkle:edSignature        → <base64 from release-info.sh>
    enclosure url              → https://github.com/12ian34/miniti/releases/download/vX.Y.Z/miniti-X.Y.Z.dmg
  Keep prior <item>s (Sparkle renders "what's changed since your version" from them).

- lib/releaseMetadata.ts (consumed by app/api/version/route.ts):
    MACOS_LATEST_VERSION → X.Y.Z once the Sparkle DMG is live
    MACOS_MIN_VERSION / IOS_MIN_VERSION are 2.6.0 since 2026-10-02: the backend's client-auth mode is `require`, so anything older cannot authenticate
    IOS_LATEST_VERSION   → X.Y.Z only once the App Store build is live
    legacy force-update notes → keep concise and platform-appropriate
  Do not touch MACOS_MIN_VERSION / IOS_MIN_VERSION unless you're intentionally force-updating.
  Leave LINUX_LATEST_VERSION / LINUX_MIN_VERSION alone: the Linux app (../miniti-linux) has its own release line and checklist.

Deploy.
```

Only bump a platform's real `*_LATEST_VERSION` once that platform's build is actually installable. Supported clients receive their own `X-App-Version` from this route, suppressing the removed home-screen optional-update banner; below-minimum clients still receive the real latest version. The two platforms ship independently, and Sparkle's appcast remains the normal macOS update source.

`app/api/version/route.test.ts` asserts supported-client suppression and below-minimum force-update behavior alongside the platform constants. Run `npm test` in `miniti-api` before pushing, since a push to `main` is a production deploy.

Sanity-check once deployed:

```sh
curl -s https://api.miniti.app/appcast.xml | grep -E "shortVersionString|sparkle:version"
```

### 6. Re-verify the live URL matches local bytes

```sh
bash scripts/release-info.sh
```

The `URL matches local` line should now be `[ok]`, not `[warn]`.

### 7. Smoke-test Sparkle end-to-end

On a Mac running the previous version:

1. Launch Miniti.
2. **Miniti menu → Check for Updates…**
3. Expect: "A new version of Miniti is available!" dialog with release notes for X.Y.Z.
4. Click **Install Update** → download → verify → quit → install → relaunch.
5. About window shows X.Y.Z (build N). Meeting history and settings intact.

If Sparkle says "up to date" incorrectly: check `sparkle:version` in the appcast is strictly greater than the installed build number.

If Sparkle says "signature error": the public key in the installed app's `Info.plist` doesn't match the key that signed the DMG. Investigate; do not ship.

If Sparkle downloads the update but fails when quitting/installing with `Failed copying system domain rights: -60005`, the installed app is missing Sparkle's sandboxed installer-launcher setup. This cannot be fixed server-side for that already-installed build. Ship a fixed macOS DMG that includes `SUEnableInstallerLauncherService = true` plus the `com.miniti.app-spks` / `com.miniti.app-spki` mach lookup exceptions; affected users must install that DMG manually once, then Sparkle should work going forward.

### 8. iOS: upload + submit

```sh
fastlane ios release version:X.Y.Z build:N
fastlane ios submit version:X.Y.Z build:N
```

The first command uploads the binary and metadata. Wait for Apple to process the build, then the second command attaches that exact build, submits it for review, and enables automatic release after approval. If a build is already waiting for review and must be replaced, `fastlane ios cancel_review` pulls it first (2.10.0: build 123 was replaced by 124 this way).

Before submission, confirm the release already has current review info and screenshots in App Store Connect. When the UI changed, regenerate the screenshots from the real app rather than editing them by hand:

```sh
scripts/screenshots/all.sh          # build, capture iPhone + iPad + Mac, render fastlane/screenshots/en-US and mirror to en-GB
fastlane ios screenshots version:X.Y.Z   # upload after eyeballing every PNG
fastlane ios screenshot_sets        # confirm every locale on App Store Connect shows only the new sets; prune:true removes stale display types
```

App Store Connect has en-US and en-GB listings. Deliver only replaces locales it has files for, so a missing locale silently keeps its old screenshots; that is why `all.sh` mirrors en-US into en-GB.

See [scripts/screenshots/README.md](scripts/screenshots/README.md). The macOS cards under `scripts/screenshots/out/framed/` are for the website and social posts.

### 9. Publish customer-facing sources, commit + tag + push

Immediately before a platform becomes public, replace `Unreleased` with the ship date in `CHANGELOG.md` and update the website entry's status/current marker. If one platform is still waiting for App Review, do not describe it as already available without an explicit pending label.

Validate the documentation and website before pushing:

```sh
cd ../miniti-docs
# mint refuses Node 25+; use the Homebrew LTS on this machine. Unset NODE_OPTIONS first if a terminal
# multiplexer injected a --require preload that no longer exists (node fails with MODULE_NOT_FOUND).
unset NODE_OPTIONS
export PATH=/opt/homebrew/opt/node@22/bin:$PATH
mint validate
mint broken-links

cd ../minitidotapp
git diff --check
```

Push `../minitidotapp` main to deploy Netlify and `../miniti-docs` main to deploy Mintlify. Site and docs changes should go live alongside the release they describe, not while the matching platform build is unavailable.

Then commit, tag, and push the app release:

```sh
git add -A
git commit -m "Release vX.Y.Z"
git tag vX.Y.Z
git push origin main vX.Y.Z
```

### 10. Cleanup (not blocking)

- Delete stale/broken blobs if any: `netlify blobs:delete downloads miniti-OLD.dmg`.
- If any release-process behavior changed during this ship, update [AGENTS.md](AGENTS.md), [docs/reference/distribution.md](docs/reference/distribution.md), and [fastlane/RUNBOOK.md](fastlane/RUNBOOK.md) if their guidance would otherwise go stale.

## Common failures and fixes

| Symptom | Fix |
|---|---|
| `fastlane mac release` aborts with "app-sandbox entitlement MISSING" | The Sparkle re-sign step stripped entitlements. Do NOT ship. See the v1.24.0 postmortem in `docs/reference/distribution.md` — the `resign_sparkle_framework` lane must pass `--entitlements` when re-signing the outer app. |
| Notarization rejects Sparkle nested binaries | Sparkle framework's Updater.app / Autoupdate / XPC services weren't signed with Developer ID + timestamp. The `resign_sparkle_framework` lane handles this; confirm it ran. |
| Sparkle says "update improperly signed" | Public key in `Info.plist` doesn't match the signature on the DMG. Re-run `sign_update miniti.dmg`, redeploy appcast. |
| Sparkle says "up to date" when it shouldn't | `sparkle:version` in appcast ≤ installed build's `CFBundleVersion`. Bump and redeploy. |
| Sparkle downloads but fails install with `Failed copying system domain rights: -60005` | The installed sandboxed app lacks Sparkle's installer-launcher service setup. Server/appcast changes cannot repair that installed build. Ship a fixed DMG with `SUEnableInstallerLauncherService = true` and `com.miniti.app-spks` / `com.miniti.app-spki` mach lookup exceptions; affected users install it manually once. |
| First update attempt says Miniti was prevented from modifying apps, then retry works | Miniti's bundle ID ends in `.app`, which collides with Sparkle 2.9.1's cache naming on current macOS. Pin Sparkle 2.9.3+ (currently 2.9.5). The transition from an older build may still fail once because the installed old build runs the updater; after the fixed build is installed, future updates use the corrected cache path. |
| "My history is wiped" after update | Sandbox entitlement was stripped → app points at a fresh non-sandboxed SwiftData store. Users' data is still at `~/Library/Containers/com.miniti.app/Data/...` — intact. Ship a hotfix that preserves entitlements. |
| `which sign_update` returns nothing | Symlink the Sparkle SPM tools — see "Before you start" above. |
| iOS `exportArchive No Accounts` / `No signing certificate "iOS Distribution" found` | The machine has no Apple Distribution certificate or Xcode account (both are lost in a Migration Assistant transfer). Sign into Xcode → Settings → Accounts and let it create the certificate. See `fastlane/RUNBOOK.md` § `fastlane ios release`. macOS releases are unaffected. |
| iOS build number ends up one ahead of the shipped macOS DMG | Both targets share `CURRENT_PROJECT_VERSION`, and the iOS lanes auto-increment it unless `build:N` is passed. Pass it explicitly when macOS shipped first. |
| The DMG retains the previous build number | `fastlane mac release` does not increment it. Set every `CURRENT_PROJECT_VERSION` and the Mac plist build before archiving; verify the built bundle and pass the same `build:N` to iOS upload lanes. |
| Vercel refuses the backend push as a "non-team member" commit | The GitHub user is linked to another Vercel account (2026-10-16: a second account signed in with GitHub). Sign into the team account with GitHub again. Interim: `git archive HEAD` into a folder with `.vercel/project.json` and `vercel --prod --archive=tgz` there, which carries no commit author. |
| DMG URL returns 404 | Netlify blob upload didn't happen, or the marketing site's `/dmg/*` route is misconfigured. |
| DMG URL returns 502 for a larger build | The marketing site's download function is buffering and base64-encoding the binary. Deploy the modern streamed `Response` implementation; Netlify's effective buffered binary limit is about 4.5 MB. |
| Build number in built app differs from `Info.plist` | `CURRENT_PROJECT_VERSION` in pbxproj wins. Update both in sync. |

## Key management

Do not lose the Sparkle private key. It lives in macOS Keychain (search "Sparkle", account `ed25519`) on the release machine. Back up to 1Password:

```sh
generate_keys -x ~/miniti-sparkle-private.pem
# store the .pem in 1Password, then delete the local file
```

Losing the key means you cannot ship Sparkle updates to already-installed clients — because the public key baked into those installations would no longer match your signatures. Recovery would require shipping a new non-Sparkle DMG with a new public key and waiting for every user to migrate manually. Don't let it come to that.

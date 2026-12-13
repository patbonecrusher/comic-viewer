# Releasing Comic Viewer

Bundle ID `com.patlaplante.ComicViewer`. Everything is driven by `build.sh`; see `./build.sh --help`. Personal settings (`TEAM_ID`, `ASC_KEY_ID`,
`ASC_ISSUER_ID`, `TAP_DIR`) come from `~/.config/mac-app-kit/defaults.env` or `./.release.env` (git-ignored).

## Direct download (Developer ID + notarization) and Homebrew

```sh
Tools/release.sh                              # notarized universal zip → GitHub release → cask update in the tap
```

Needs a *Developer ID Application* certificate in the keychain and the Homebrew tap checked out at `$TAP_DIR`. Install: `brew install --cask patbonecrusher/tap/comic-viewer`.

## Mac App Store

One-time: *Apple Distribution* + *Mac Installer Distribution* certs, App ID, Mac App Store provisioning profile at
`Resources/ComicViewer.provisionprofile` (git-ignored), app record in App Store Connect, API key.

```sh
# bump CFBundleVersion (must strictly increase) in Resources/Info.plist, then:
./build.sh --universal --sign appstore --pkg --upload
Tools/asc.py all        # metadata (Marketing/listing.json), screenshots (Marketing/screenshot-*.png), price, review contact, build
Tools/asc.py submit
```

App Privacy has no public API: App Store Connect → App Privacy → Get Started → answer → **Publish** (the Publish button matters).

Notes: `build.sh` signs with the certificate embedded in the provisioning profile (App Store Connect rejects any other),
strips extended attributes before signing (ITMS-91109), and distribution-signed builds cannot be launched locally —
use `--sign dev` for local testing and screenshots.

## iCloud

The app's own iCloud Drive folder needs the container `iCloud.com.patlaplante.ComicViewer`, created once in the developer
portal (Identifiers → iCloud Containers → +) and assigned to the App ID (Identifiers → the App ID → iCloud → Configure).
Then fetch profiles that grant it:

```sh
Tools/asc.py profiles     # → Resources/ComicViewer.provisionprofile, -devid.provisionprofile, -dev.provisionprofile (git-ignored)
```

`build.sh` embeds the profile for the signing mode and claims the iCloud entitlements only when the profile grants the
container; without one (or with `--sign none`) the app builds as before and simply has no iCloud folder. Profiles expire
with their certificates; rerun the command to renew them.

## iPhone and iPad

The iOS app lives in `iOS/` and shares `ComicCore` with the Mac app. Its Xcode project is generated (needs `xcodegen`):

```sh
iOS/generate.sh                               # writes iOS/Local.xcconfig (signing team, git-ignored) and the .xcodeproj
open iOS/ComicViewerMobile.xcodeproj          # choose a simulator or your device and Run
```

It uses the Mac app's bundle ID and iCloud container, so comics the Mac app keeps in iCloud show up on the phone, and
the two can be one App Store record. Launch arguments for screenshots and testing: `-openFirst YES`, `-startPage 12`,
`-panelMode YES`, `-testScript nnLnP` (n next, p previous, L sideways, P upright). The icon comes from
`swift run MakeIcon --ios iOS/Assets.xcassets/AppIcon.appiconset/AppIcon.png`.

### iPhone and iPad on the App Store

The iOS app ships on the Mac app's App Store record (same bundle ID). Bump `MARKETING_VERSION` / `CURRENT_PROJECT_VERSION`
in `iOS/project.yml`, then archive and upload with the App Store Connect API key (automatic signing):

```sh
iOS/generate.sh
KEY=~/.appstoreconnect/private_keys/AuthKey_$ASC_KEY_ID.p8
AUTH=(-allowProvisioningUpdates -authenticationKeyPath $KEY -authenticationKeyID $ASC_KEY_ID -authenticationKeyIssuerID $ASC_ISSUER_ID)
xcodebuild -project iOS/ComicViewerMobile.xcodeproj -scheme ComicViewerMobile -destination generic/platform=iOS \
    -configuration Release -archivePath build/ios.xcarchive archive $AUTH
# export.plist: method app-store-connect, destination upload, signingStyle automatic, teamID $TEAM_ID (keep it out of the repo)
xcodebuild -exportArchive -archivePath build/ios.xcarchive -exportOptionsPlist export.plist -exportPath build/ios-export $AUTH

Tools/asc.py --ios add-version 1.4    # first time only: adds the iOS platform to the app record
Tools/asc.py --ios all                # Marketing/listing-ios.json over listing.json, review-notes-ios.md, Marketing/ios/*.png, build
Tools/asc.py --ios submit             # each platform is submitted by itself
```

Screenshots: 6.9" iPhone (1320×2868, `Marketing/ios/iphone-*.png`) and 13" iPad (2064×2752, `ipad-*.png`), taken in the
simulators with public-domain comics copied into the app's Documents folder (`xcrun simctl get_app_container <device>
com.patlaplante.ComicViewer data`) and the launch arguments above; `xcrun simctl io <device> screenshot`.

## Ask Claude and the store listing

The Mac app's optional Ask Claude button uses the reader's own Anthropic API key. The listing, `docs/privacy.html` and
`Marketing/review-notes.md` say so; keep them in step if the feature changes. It is the reason for the
`com.apple.security.network.client` entitlement.

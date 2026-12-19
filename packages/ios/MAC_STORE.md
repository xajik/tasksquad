# TaskSquad for the Mac App Store

The Catalyst workspace shares the iOS app's bundle ID, URL scheme, version and build number. It connects to agents on machines configured separately. The desktop host in packages/macos has its own distribution channel, CLI and updater.

Run these from packages/ios with Xcode signed in to the team in fastlane/Appfile.

```sh
./scripts/fastlane mac package
./scripts/fastlane mac verify
./scripts/fastlane mac beta
```

The package lane generates TaskSquadStore.xcodeproj, archives both architectures, then exports and verifies .build/StoreMac/export/TaskSquad.pkg. The verify lane checks the installer and app signatures, sandbox, outbound network access, bundle ID, version and build number. Pass `pkg:path/to/TaskSquad.pkg` to verify another export. The beta lane verifies the package again and uploads it. It needs `ASC_API_KEY_PATH`, described in README.md.

To release with iOS, use the combined lanes in README.md. The App Store Connect record for ai.tasksquad.portal must have the macOS platform added before the first Mac upload.

## Sample workspace

Start the isolated fixture from packages/ios with the existing fixture virtual environment.

```sh
.build/fixture-env/bin/python scripts/workspace_fixture.py --seed ../../launch/media/native/sample-workspace.json
```

In another terminal in packages/ios, generate the project and run the Mac UI test. Xcode's native test runner looks in Debug for the Catalyst app.

```sh
xcodegen generate --spec mac-store.yml
mkdir -p .build/StoreMac/Build/Products/Debug
ln -sfn ../Debug-maccatalyst/TaskSquad.app .build/StoreMac/Build/Products/Debug/TaskSquad.app
xcodebuild -project TaskSquadStore.xcodeproj -scheme StoreWorkspace -destination 'platform=macOS,variant=Mac Catalyst' -derivedDataPath .build/StoreMac -skipPackagePluginValidation DEVELOPMENT_TEAM=83S2462FEL -allowProvisioningUpdates test
```

Use only screenshots of this edition for the Mac listing. Check browser sign-in, Keychain restore, attachment access, project switching and sign-out on the signed build. Give App Review an isolated workspace with a connected agent and verify its credentials before submission.

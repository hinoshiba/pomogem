# Xcode Cloud verification

Use the checked-in `PomoGem.xcodeproj` and its shared schemes.
The hooks run automatically in Xcode Cloud. They do not create a workflow.

| Platform | Scheme | Supported actions |
| --- | --- | --- |
| iOS | `PomoGem` | Build and Test |

1. Retire any old release workflow first. In Xcode, select the existing app
   record and authorized team. Grant Xcode Cloud access only to this repository.
   Use a supported Xcode version with the SDKs required by the project.
2. Create a verification workflow with a branch change condition limited to
   `main`. Remove other branch, tag and PR triggers. Select **Build** first.
   Remove Archive and all distribution, upload and TestFlight actions.
   Leave custom secrets empty. Do not install XcodeGen or regenerate the project.
3. Run a reviewed revision of `main` and inspect the action result. Manual starts
   and rebuilds must identify `main` through the branch or Git reference. A missing
   reference stops the hook. Use a branch change on `main` if neither is available.
   Only enable the actions listed above.

For Test, select an iPhone simulator and start with the PomoGemTests unit
target. Keep long-running and permission-dependent UI cases in dedicated
test runs. A cloud build does not validate CloudKit or Screen Time on devices.

Enforce these restrictions in the service. A checkout can change its own
hooks. Keep fork and pull request builds in GitHub Actions without Apple
credentials. Run `./ci_scripts/test.sh` locally to check the hook policy.

[Release instructions](../Docs/RELEASING.md) · [Apple setup](https://developer.apple.com/documentation/xcode/setting-up-your-project-to-use-xcode-cloud) · [Build scripts](https://developer.apple.com/documentation/xcode/writing-custom-build-scripts)

# Public repository

- This repository is public. Check staged files, commit metadata, PR text, CI logs
  and artifacts for private information before publishing. Use a public author
  address or a verified GitHub noreply address.
- Use synthetic fixtures. Keep real study records, Screen Time selections and
  CloudKit data out of commits, reports, screenshots and test output.
- Keep local paths, credentials, signing material and private settings out of the
  checkout and public logs. Avoid environment dumps. Report suspected exposure
  privately as described in [SECURITY.md](SECURITY.md).
- Keep [Xcode Cloud verification](ci_scripts/README.md) separate from
  [releases](Docs/RELEASING.md). Run `./ci_scripts/test.sh` after changing
  verification hooks. Public PR jobs need no Apple secrets.

## Reserved App Store tags

Reserve `appstore-ios-vX.Y.Z-buildN` for the release owner.

- Keep public CI and Xcode Cloud verification separate from distribution.
  A pull request, branch change, or ordinary version tag does not authorize
  an App Store upload or submission.
- Only a protected, signed, annotated tag matching a privately approved
  `main` commit, platform, version, and build may start the private release
  process. That approval includes App Review submission and automatic
  publication after Apple approves the version.
- Keep manual release checks in effect. Stop on missing approval, failed
  checks, or a conflicting upload. Never move or reuse a release tag.

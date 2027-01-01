# Security fix

You are given finding keys, each `<GHSA id>|<package>` or `deprecated|<package>`. Their rows in the
open issue labelled `dependency-audit` (`gh issue list --label dependency-audit --state open --json
body`) give the severity, the projects and the advisory link.

1. For each key, find how the package arrives (`dotnet nuget why InTest.sln <package>`; a scaffold
   pin is in `InitCommand.cs`) and the lowest fixed version, or for a deprecation the replacement.
2. Sort the keys. **In policy:** a fixed version exists that CONTRIBUTING.md's "Dependency policy"
   and `scripts/maintenance/holds.json` allow. **Out of policy:** the only fix is a major, a
   prerelease or against a hold, or no fix exists.
3. If any key is in policy, fix all the in-policy keys in one commit and leave every out-of-policy
   key alone: a later run takes it, because it must be its own pull request.
   Otherwise take exactly one out-of-policy key, the most severe:
   - **A fix exists but is outside policy:** apply it, changing nothing else.
   - **No fix exists:** suppress that one advisory with NuGet's `NuGetAuditSuppress` item in
     `Directory.Build.props`, with a comment giving the advisory link, the reason and a date to look
     again. Suppress nothing else. A deprecation cannot be suppressed this way: report it and commit
     nothing.
4. Move the coupled sites with any version, and pin a transitive package with both halves. Add a
   `Security` entry under `CHANGELOG.md`'s `Unreleased` when a shipped package or a scaffold pin is
   affected.
5. Verify, with `-p:NuGetAudit=false` on restore, build and test (a key you left for a later run
   would otherwise fail them): `dotnet restore InTest.sln --force`; `dotnet build InTest.sln`; the handled findings are
   gone from `dotnet list InTest.sln package --vulnerable --include-transitive --no-restore` (or
   `--deprecated --no-restore`; for a suppressed one, report whether it is still listed); the five
   fast suites pass (all but `InTest.Golden.Tests`, per CLAUDE.md's "Commands").
6. Commit (`fix(deps): <package and advisory>`; for out of policy, the message says which rule it
   breaks), then report. `Addresses:` lists only the keys handled by this commit; name the keys you
   left and why in the text.

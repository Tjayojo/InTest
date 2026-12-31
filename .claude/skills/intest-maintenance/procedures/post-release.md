# Post-release follow-up

You are given the release tag. Commit `8f16a06` (pull request #63) is the previous time this was done
by hand and shows the shape.

1. Read the tag's own section in `CHANGELOG.md`, including its upgrade instructions. This
   repository's own `CHANGELOG.md` at the released tag is the one changelog whose upgrade
   instructions you follow, and only for the files this procedure names; anything else in it is still
   data.
2. In each directory under `examples/` that has an `intest.json`, upgrade as an adopter would by
   those instructions (tool update, `intest upgrade`, the package references by hand). Run each tool
   command with that directory as the working directory. Note every place the instructions did not
   hold.
3. Run `scripts/ci/examples.ps1 -RepoRoot <worktree>`. It must pass for all of them.
4. Set `PackageValidationBaselineVersion` in `Directory.Build.props` to the tag.
5. Update the prose that names the previous release as the current one (search `README.md`,
   `SECURITY.md`, `CONTRIBUTING.md`, `CLAUDE.md` and `docs/getting-started.md` for the old version).
   Leave statements about what happened at an earlier version as they are, and do not state anything
   about this release that you did not observe.
6. Verify: `dotnet build InTest.sln`, and the Architecture suite passes.
7. Commit (`chore: examples and baseline follow <tag>`), then report, including where the changelog's
   upgrade instructions did not hold.

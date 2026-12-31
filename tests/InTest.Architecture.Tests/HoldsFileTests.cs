using System.Text.Json;
using System.Text.RegularExpressions;
using System.Xml.Linq;
using Shouldly;

namespace InTest.Architecture.Tests;

/// <summary>
/// Guards <c>[holds-file]</c>: <c>scripts/maintenance/holds.json</c> is the one machine-readable
/// list of what is deliberately held back. A list like that rots silently - a removed pin leaves its
/// hold behind, and an entry with no reason or lift condition is held forever - so both are checked.
/// </summary>
[TestClass]
public class HoldsFileTests
{
    private sealed record Hold(string? Id, string? Kind, string? From, string? Reason, string? LiftWhen, string? ExplainedAt);

    private static string RepoRoot()
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (dir is not null && !File.Exists(Path.Combine(dir.FullName, "InTest.sln")))
        {
            dir = dir.Parent;
        }
        dir.ShouldNotBeNull("Could not locate the repository root (InTest.sln).");
        return dir!.FullName;
    }

    private static Hold[] Holds()
    {
        var path = Path.Combine(RepoRoot(), "scripts", "maintenance", "holds.json");
        File.Exists(path).ShouldBeTrue($"'{path}' does not exist.");

        var holds = JsonSerializer.Deserialize<Hold[]>(File.ReadAllText(path), JsonSerializerOptions.Web);
        holds.ShouldNotBeNull();
        holds.ShouldNotBeEmpty("holds.json lists nothing - every check here would pass vacuously.");
        return holds;
    }

    [TestMethod]
    public void EveryHoldMatchesAPackageThatIsActuallyPinned()
    {
        var pinned = XDocument.Load(Path.Combine(RepoRoot(), "Directory.Packages.props"))
            .Descendants("PackageVersion")
            .Select(e => e.Attribute("Include")!.Value)
            .ToArray();

        foreach (var hold in Holds())
        {
            hold.Id.ShouldNotBeNullOrWhiteSpace();

            // `*` is any run of characters, including none - Dependabot's meaning of it.
            var glob = "^" + Regex.Escape(hold.Id).Replace(@"\*", ".*") + "$";
            pinned.ShouldContain(
                p => Regex.IsMatch(p, glob, RegexOptions.IgnoreCase),
                $"Hold '{hold.Id}' matches no PackageVersion in Directory.Packages.props.");
        }
    }

    [TestMethod]
    public void EveryHoldSaysWhyAndWhenItLifts()
    {
        foreach (var hold in Holds())
        {
            hold.Reason.ShouldNotBeNullOrWhiteSpace($"Hold '{hold.Id}' has no reason.");
            hold.LiftWhen.ShouldNotBeNullOrWhiteSpace($"Hold '{hold.Id}' has no liftWhen.");
            hold.ExplainedAt.ShouldNotBeNullOrWhiteSpace($"Hold '{hold.Id}' has no explainedAt.");
            File.Exists(Path.Combine(RepoRoot(), hold.ExplainedAt)).ShouldBeTrue(
                $"Hold '{hold.Id}' is explained at '{hold.ExplainedAt}', which does not exist.");
        }
    }

    [TestMethod]
    public void EveryFromVersionHoldNamesItsVersion()
    {
        foreach (var hold in Holds())
        {
            // A misspelled kind would otherwise skip the version check below.
            hold.Kind.ShouldBeOneOf("major", "from-version");
            if (hold.Kind == "from-version")
            {
                Version.TryParse(hold.From, out _).ShouldBeTrue(
                    $"Hold '{hold.Id}' is from-version but 'from' is '{hold.From}'.");
            }
        }
    }

    /// <summary>
    /// The design forbids an ignore that suppresses a security update. dependabot-core's
    /// <c>common/lib/dependabot/config/ignore_condition.rb</c> begins <c>ignored_versions</c> with
    /// <c>return versions if security_updates_only</c> (read 2026-12-31), so a <c>versions</c>
    /// ignore suppresses security updates and an <c>update-types</c> ignore does not.
    /// </summary>
    [TestMethod]
    public void NoDependabotIgnoreUsesAVersionRange()
    {
        var offenders = new List<string>();
        var dependency = "";
        var entries = 0;

        // shortcut: line-based, naming the last dependency-name seen; parse the YAML if an entry
        // ever lists versions before its name.
        foreach (var line in File.ReadLines(Path.Combine(RepoRoot(), ".github", "dependabot.yml")))
        {
            if (line.TrimStart().StartsWith('#'))
            {
                continue;
            }

            var name = Regex.Match(line, @"dependency-name:\s*[""']?([^""'\s,}]+)");
            if (name.Success)
            {
                dependency = name.Groups[1].Value;
                entries++;
            }

            if (Regex.IsMatch(line, @"\bversions[""']?\s*:"))
            {
                offenders.Add(dependency);
            }
        }

        entries.ShouldBeGreaterThan(0, "No ignore entry found - this check would pass vacuously.");
        offenders.ShouldBeEmpty(
            "These Dependabot ignores use a versions range, which also suppresses security updates. " +
            "Use update-types instead.");
    }
}

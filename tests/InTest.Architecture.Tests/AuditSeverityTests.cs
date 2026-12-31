using System.Xml.Linq;
using Shouldly;

namespace InTest.Architecture.Tests;

/// <summary>
/// Guards <c>[packable-means-shipped]</c>: NuGet audit findings are errors exactly where a project
/// is packable, and warnings where it sets <c>IsPackable</c> to <c>false</c>. The rule rots silently
/// in two directions - a shipped project marked unpackable stops failing on an advisory, and a new
/// fixture project without the property blocks the whole solution's restore again - so both are
/// checked against the project files, discovered rather than listed.
/// </summary>
[TestClass]
public class AuditSeverityTests
{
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

    private static string[] Projects(params string[] topDirectories)
    {
        var projects = new List<string>();
        foreach (var top in topDirectories)
        {
            var found = Directory.GetFiles(Path.Combine(RepoRoot(), top), "*.csproj", SearchOption.AllDirectories);

            // Per directory, not on the total: one emptied or renamed directory must not hide
            // behind the others.
            found.ShouldNotBeEmpty($"No .csproj found under {top}/ - this guard would pass vacuously.");
            projects.AddRange(found);
        }
        return projects.ToArray();
    }

    private static bool DeclaresNotPackable(string csprojPath) =>
        XDocument.Load(csprojPath).Descendants("IsPackable")
            .Any(e => string.Equals(e.Value.Trim(), "false", StringComparison.OrdinalIgnoreCase));

    [TestMethod]
    public void TargetsFileDemotesExactlyTheFourAuditCodesWhereNotPackable()
    {
        var path = Path.Combine(RepoRoot(), "Directory.Build.targets");
        File.Exists(path).ShouldBeTrue($"'{path}' does not exist.");

        // Every occurrence in the file, so a second, unconditioned demotion cannot sit beside the
        // conditioned one unnoticed.
        var demotion = XDocument.Load(path).Descendants("WarningsNotAsErrors").ShouldHaveSingleItem();

        demotion.Parent!.Attribute("Condition")?.Value.ShouldBe("'$(IsPackable)' == 'false'");
        demotion.Value.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
            .ShouldBe(["$(WarningsNotAsErrors)", "NU1901", "NU1902", "NU1903", "NU1904"], ignoreOrder: true);
    }

    [TestMethod]
    public void EveryProjectUnderSrcIsPackableAndSoStaysStrict()
    {
        Projects("src").Where(DeclaresNotPackable).ShouldBeEmpty(
            "A project under src/ sets IsPackable=false, which demotes its NuGet audit findings to " +
            "warnings (Directory.Build.targets). Shipped code must fail on an advisory.");
    }

    [TestMethod]
    public void EveryFixtureProjectDeclaresItIsNotPackable()
    {
        Projects("samples", "tests", "examples").Where(p => !DeclaresNotPackable(p)).ShouldBeEmpty(
            "These fixture projects lack <IsPackable>false</IsPackable>, so an advisory reaching " +
            "them fails the build as if they shipped (Directory.Build.targets).");
    }
}

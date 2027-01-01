using System.Text.RegularExpressions;
using Shouldly;

namespace InTest.Architecture.Tests;

/// <summary>
/// Guards <c>[packaged-as-agents]</c>: the scheduled maintenance routine is prompts under
/// <c>.claude/</c> that run unattended, so a lost model pin, a reviewer that can edit, or a mode with
/// no procedure would only show up on the maintainer's machine, after the fact.
/// </summary>
[TestClass]
public class MaintenanceRoutineFilesTests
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

    private static string Read(params string[] parts)
    {
        var path = Path.Combine([RepoRoot(), .. parts]);
        File.Exists(path).ShouldBeTrue($"'{path}' does not exist.");
        return File.ReadAllText(path);
    }

    /// <summary>The lines between the opening and closing <c>---</c> of a markdown file.</summary>
    private static string[] Frontmatter(string text)
    {
        var lines = text.Split('\n').Select(l => l.TrimEnd()).ToArray();
        lines[0].ShouldBe("---", "No frontmatter.");
        var end = Array.IndexOf(lines, "---", 1);
        end.ShouldBeGreaterThan(0, "The frontmatter is never closed.");
        return lines[1..end];
    }

    private static string[] Agent(string name) => Frontmatter(Read(".claude", "agents", name + ".md"));

    [TestMethod]
    public void BothAgentsArePinnedToSonnet()
    {
        Agent("intest-maintainer").ShouldContain("model: sonnet");
        Agent("intest-maintenance-reviewer").ShouldContain("model: sonnet");
    }

    [TestMethod]
    public void TheReviewerHasNoEditOrWriteTool()
    {
        // No "tools:" line means every tool, so exactly one must exist.
        var tools = Agent("intest-maintenance-reviewer")
            .Where(l => l.StartsWith("tools:", StringComparison.Ordinal))
            .ShouldHaveSingleItem();

        tools.Length.ShouldBeGreaterThan("tools:".Length, "A YAML list on later lines would pass vacuously.");
        tools.ShouldNotContain("Edit");
        tools.ShouldNotContain("Write");
    }

    [TestMethod]
    public void EveryModeTheCommandAcceptsHasAProcedure()
    {
        var hint = Frontmatter(Read(".claude", "skills", "intest-maintenance", "SKILL.md"))
            .Where(l => l.StartsWith("argument-hint:", StringComparison.Ordinal))
            .ShouldHaveSingleItem();

        var modes = Regex.Match(hint, "--mode <([^>]+)>").Groups[1].Value.Split('|');
        modes.ShouldBe(["security", "repair", "post-release", "weekly"]);

        foreach (var mode in modes)
        {
            Read(".claude", "skills", "intest-maintenance", "procedures", mode + ".md")
                .ShouldNotBeNullOrWhiteSpace();
        }
    }

    [TestMethod]
    public void WorktreesAndLocalSettingsStayUntracked()
    {
        var ignored = Read(".gitignore").Split('\n').Select(l => l.Trim()).ToArray();

        // Whole lines, so the .claude/worktrees/ entry cannot satisfy the .worktrees/ one, which is
        // where the routine makes its worktree.
        ignored.ShouldContain(".worktrees/");
        ignored.ShouldContain(".claude/worktrees/");
        ignored.ShouldContain(".claude/settings.local.json");
    }
}

using System.Text.RegularExpressions;
using Bevy;
using Xunit;

namespace Bevy.Tests;

/// <summary>
/// The split radiance cascades over the bridge's field and the camera's view (gi_split.slang), the
/// hand the RadianceCascades module declares in rc_split.slang given over what the bridge holds.
/// </summary>
[Collection("engine")]
public sealed class SplitCascadesTests(Xunit.Abstractions.ITestOutputHelper output)
{
    // The kernel's passes in the order the module runs them each frame, askCascade and merge once
    // for each cascade they run over.
    private static readonly string[] Passes =
    [
        "clear_table", "keep_probes", "ask_seen", "ask_cascade", "trace_seen", "count_seeds", "take_seeds",
        "trace_seeds", "keep_light", "merge_cascade", "gather_seen",
    ];

    /// <summary>
    /// The bridge compiles each pass of the split cascades from its own copy of the kernel, the
    /// module's rc_split among the modules it writes out for import.
    /// </summary>
    /// <remarks>
    /// Each pass is a program of its own, made as the world probes make theirs, and is read as
    /// compiled once the bridge has turned its Slang into WGSL with the modules it carries, so a
    /// module the bridge leaves out, a name the module and the bridge's own modules both declare,
    /// or a hand that does not give what an interface asks fails here on every device the suite
    /// runs on. The passes listed are the kernel's entries, every one, so a pass added to the
    /// kernel is compiled here too.
    /// </remarks>
    [SkippableFact]
    public void TheBridgeCompilesEachPassOfTheSplitCascades()
    {
        Needs.Shaders();
        using var source = typeof(SceneField).Assembly.GetManifestResourceStream("Bevy.Kernels.gi_split.slang")!;
        var entries = Regex.Matches(new StreamReader(source).ReadToEnd(), @"\[shader\(""compute""\)\](?:\s*\[[^\]]*\])*\s*void\s+(\w+)\s*\(")
            .Select(entry => entry.Groups[1].Value).Order(StringComparer.Ordinal);
        Assert.Equal(entries, Passes.Order(StringComparer.Ordinal));

        // A program's state is read from the world, so the passes that did not compile are listed
        // within the run, once none is compiling.
        var programs = Array.Empty<ShaderProgram>();
        var failed = new List<string>();
        new PictureRun
        {
            Width = 64,
            Height = 36,
            Frames = 3600,
            Scene = ecs =>
            {
                PictureRun.Camera(ecs);
                programs = [.. Passes.Select(pass => Shaders.KernelProgram(typeof(SceneField).Assembly, "gi_split.slang", entry: pass))];
            },
        }.Until("compiled", _ =>
        {
            if (programs.Length == 0 || programs.Any(program => program.State == ShaderProgramState.Compiling))
                return false;
            failed = [.. Passes.Zip(programs).Where(pass => pass.Second.State != ShaderProgramState.Ready)
                .Select(pass => $"{pass.First} {pass.Second.State}: {pass.Second.Diagnostics}")];
            return true;
        }).Go();

        output.WriteLine($"{programs.Length} passes, {programs.Length - failed.Count} compiled");
        Assert.True(failed.Count == 0, string.Join("\n", failed));
    }
}

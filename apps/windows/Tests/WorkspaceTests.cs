namespace Agent2SSHNative;

internal static class WorkspaceTests
{
    private static void Check(bool condition, string name)
    {
        if (!condition) throw new InvalidDataException(name);
    }

    internal static void Verify()
    {
        HostInventoryAndOverlays();
        TransferOwnershipAndProgress();
        Console.WriteLine("PASS first-use state, temporary workspace layout and transfer identity");
    }

    private static void HostInventoryAndOverlays()
    {
        Check(WorkspaceLayout.HostState(true, 0, false) == WorkspaceHostState.Loading,
            "An inventory read in progress suppresses first-use actions");
        Check(WorkspaceLayout.HostState(false, null, true) == WorkspaceHostState.Failed,
            "A failed read cannot stand in for empty inventory");
        Check(WorkspaceLayout.HostState(false, null, false) == WorkspaceHostState.Waiting,
            "No completed read cannot stand in for empty inventory");
        Check(WorkspaceLayout.HostState(false, 0, false) == WorkspaceHostState.Empty,
            "An empty authoritative inventory activates first-use actions");
        Check(WorkspaceLayout.HostState(false, 2, false) == WorkspaceHostState.Configured,
            "A non-empty authoritative inventory stays configured even without displayed rows");

        foreach (var mode in Enum.GetValues<LayoutMode>())
        {
            var layout = LayoutModePreferences.Defaults(mode);
            bool preferred = layout.Shows(LayoutRegion.Side);
            WorkspaceOverlay overlay = WorkspaceLayout.ReflowHost(default, enteringNarrow: true, preferred);
            Check(WorkspaceLayout.Shows(overlay, LayoutRegion.Side, narrow: true, preferred) == preferred,
                $"A docked host sidebar starts visible when it first becomes an overlay in {mode}");
            overlay = default;
            overlay = WorkspaceLayout.ReflowHost(overlay, enteringNarrow: false, preferred);
            Check(!WorkspaceLayout.Shows(overlay, LayoutRegion.Side, narrow: true, preferred),
                $"A dismissed narrow sidebar stays dismissed on a narrow resize in {mode}");
            overlay = WorkspaceOverlay.Open(LayoutRegion.Side);
            Check(WorkspaceLayout.Shows(overlay, LayoutRegion.Side, narrow: true, preferred),
                $"One action reopens the narrow sidebar in {mode}");
            overlay = WorkspaceOverlay.Open(LayoutRegion.Review);
            Check(!WorkspaceLayout.Shows(overlay, LayoutRegion.Side, narrow: true, preferred) &&
                  WorkspaceLayout.Shows(overlay, LayoutRegion.Review, narrow: true, preferred: false),
                $"The approval overlay replaces the host overlay in {mode}");
            Check(WorkspaceLayout.ReflowHost(overlay, enteringNarrow: true, preferred) == overlay,
                $"A width transition preserves an already open approval overlay in {mode}");
            overlay = default;
            Check(WorkspaceLayout.Shows(overlay, LayoutRegion.Side, narrow: false, preferred) == preferred &&
                  layout.Shows(LayoutRegion.Side) == preferred,
                $"Narrow and wide rendering preserve dock preference in {mode}");
        }
        Check(WorkspaceLayout.ReviewNeedsOverlay(970, 60, 250) && !WorkspaceLayout.ReviewNeedsOverlay(970, 60, 0),
            "Review docking reserves room for a docked host sidebar");
        Check(WorkspaceLayout.ReviewNeedsOverlay(940, 60, 0) && !WorkspaceLayout.ReviewNeedsOverlay(940, 0, 0),
            "Review docking only reserves rail width when the rail is shown");
        Check(WorkspaceOverlay.Peek(LayoutRegion.Files).IsPeek, "Hover stores a temporary file preview");
    }

    private static void TransferOwnershipAndProgress()
    {
        var binding = new FileTransferBinding(1, Guid.NewGuid(), "same-alias", "http://localhost:7000/", 123);
        Check(WorkspaceTransferModel.Owns(binding, binding), "Exact original pane can own the transfer");
        foreach (var different in new[]
        {
            binding with { PaneId = 2 }, binding with { TerminalId = Guid.NewGuid() },
            binding with { Host = "other" }, binding with { DaemonPid = 124 },
            binding with { Endpoint = "http://localhost:7001/" }
        })
            Check(!WorkspaceTransferModel.Owns(binding, different),
                "A replaced pane, PTY, route or daemon cannot own the transfer");
        Check(!WorkspaceTransferModel.Owns(binding, null) &&
              WorkspaceTransferModel.OnDaemon(binding, binding.Endpoint, binding.DaemonPid) &&
              !WorkspaceTransferModel.OnDaemon(binding, binding.Endpoint, binding.DaemonPid + 1),
            "A closed pane can only reconcile with the original daemon");

        var task = new TransferTask(binding, "same-alias · 1", true, "D:/source", "/destination", 1, true);
        var file = new TransferFile(Guid.NewGuid(), binding, true, "D:/source/report", "/destination/report",
            "report", false, true, 12, 0, "report", false);
        task.Items.Add(file);
        Check(WorkspaceTransferModel.Dispatch(file) == "未派发", "Waiting item is not accepted");
        file.BeginAttempt(false);
        Check(WorkspaceTransferModel.Dispatch(file) == "已发出请求，尚无接收凭据", "A request is not an acknowledgement");
        Check(WorkspaceTransferModel.ActiveCount(new[] { task, task }, []) == 1, "A batch counts once");
        Guid original = file.Id;
        TransferReconciliation.Apply(file, null, "paused");
        Check(file.Id == original && WorkspaceTransferModel.Dispatch(file) == "daemon 已接收",
            "Read-only reconciliation keeps the ID and records acceptance");
        file.BeginAttempt(true);
        file.Complete(5, 7);
        Check(file.Id == original && WorkspaceTransferModel.Bytes(file.Bytes, file.Total) == " · 12 / 12 B",
            "A resumed file retains its id and counts its offset exactly once");
        file.Restart();
        Check(file.Id != original && WorkspaceTransferModel.Dispatch(file) == "未派发",
            "A deliberate restart owns a new id with no receipt");
    }
}

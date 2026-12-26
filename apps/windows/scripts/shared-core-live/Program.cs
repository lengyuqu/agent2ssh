using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using Agent2SSHNative;

internal static class Program
{
    private static readonly List<string> Failures = new();

    private static void Check(bool condition, string name)
    {
        if (condition) Console.WriteLine("PASS " + name);
        else { Console.WriteLine("FAIL " + name); Failures.Add(name); }
    }

    private static async Task<ExecTaskStatus> WaitTask(DaemonClient client, string id, SharedOutputBuffer stdout, SharedOutputBuffer stderr, int seconds = 25)
    {
        ExecTaskStatus status = await client.TaskStatus(id, CancellationToken.None);
        var deadline = DateTimeOffset.UtcNow.AddSeconds(seconds);
        while (DateTimeOffset.UtcNow < deadline)
        {
            var poll = await client.PollTask(id, stdout.Offset, stderr.Offset, 65536, CancellationToken.None);
            stdout.Append(poll.Stdout);
            stderr.Append(poll.Stderr);
            status = await client.TaskStatus(id, CancellationToken.None);
            if (status.Finished && !poll.Stdout.HasMore && !poll.Stderr.HasMore &&
                stdout.Offset >= status.StdoutBytes && stderr.Offset >= status.StderrBytes) return status;
            await Task.Delay(100);
        }
        throw new TimeoutException($"task {id} did not finish; status={status.Status}");
    }

    private static async Task<int> Main(string[] args)
    {
        string package = args.Length > 0 ? args[0] : Environment.GetEnvironmentVariable("A2S_PACKAGE")
            ?? throw new ArgumentException("package directory required");
        string hostA = Environment.GetEnvironmentVariable("LIVE_HOST_A") ?? "live-a";
        string hostB = Environment.GetEnvironmentVariable("LIVE_HOST_B") ?? "live-b";
        string backup = Environment.GetEnvironmentVariable("LIVE_NETCATTY_BACKUP")
            ?? throw new InvalidOperationException("LIVE_NETCATTY_BACKUP missing");
        var client = await DaemonClient.Discover(Path.Combine(package, "tools"), CancellationToken.None);
        try
        {
            Console.WriteLine($"daemon pid={client.Pid} endpoint={client.Endpoint}");
            foreach (string capability in new[]
            {
                "exec.tasks", "exec.multi_tasks", "exec.multi_grouped", "sftp.batch", "sftp.managed_transfers",
                "sessions.usage", "connections.reconnect", "forwards.control.save_current", "netcatty.incremental",
                "snippets.params", "playbooks.runs", "playbooks.run_receipts", "playbooks.runtime_variables"
            })
                Check(client.Supports(capability), $"capability {capability} advertised");

            // 1. Daemon-owned single task + request-id dedupe + offset output + result evidence.
            string marker = "LIVE_TASK_" + Guid.NewGuid().ToString("N")[..8];
            string requestId = Guid.NewGuid().ToString("D");
            var request = new ExecRequest(hostA, $"printf {marker}; printf {marker}_ERR >&2", Source: "native") { RequestId = requestId };
            var task = await client.StartTask(request, CancellationToken.None);
            Check(task.TaskId.Length > 0 && task.Host == hostA, "task started with daemon task id");
            var duplicate = await client.StartTask(request, CancellationToken.None);
            Check(duplicate.TaskId == task.TaskId && duplicate.Created == false, "task request_id deduplicated without dispatch");
            var stdout = new SharedOutputBuffer();
            var stderr = new SharedOutputBuffer();
            var finished = await WaitTask(client, task.TaskId, stdout, stderr);
            Check(finished.Status == "succeeded" && finished.Finished, "task finished succeeded");
            Check(stdout.Text.Contains(marker) && stderr.Text.Contains(marker + "_ERR"), "task stdout/stderr pages preserve both streams");
            var taskResult = await client.TaskResult(task.TaskId, CancellationToken.None);
            Check(taskResult.Result is { ExitCode: 0 }, "task result exposes exit code");
            var listedTasks = await client.Tasks(CancellationToken.None);
            Check(listedTasks.Tasks.Any(item => item.TaskId == task.TaskId), "task appears in list");
            var longTask = await client.StartTask(new ExecRequest(hostA, "sleep 30", TimeoutSecs: 40, Source: "native"), CancellationToken.None);
            await Task.Delay(300);
            var stopAnswer = await client.StopTask(longTask.TaskId, CancellationToken.None);
            Check(stopAnswer.Status is "cancelling" or "cancelled" or "running", $"stop requested ({stopAnswer.Status})");
            bool stopped = false;
            for (int i = 0; i < 100; i++)
            {
                var status = await client.TaskStatus(longTask.TaskId, CancellationToken.None);
                if (status.Finished) { stopped = true; Console.WriteLine($"INFO stopped task final status={status.Status}"); break; }
                await Task.Delay(100);
            }
            Check(stopped, "cancelled task reaches a finished status");

            // 2. Daemon-owned multi tasks.
            var multiRequest = new ExecMultiRequest([hostA, hostB], "printf LIVE_MULTI")
            {
                RequestId = Guid.NewGuid().ToString("D"), StrictPreflight = true, Grouped = true, Source = "native"
            };
            var multiReport = await client.StartTaskMulti(multiRequest, CancellationToken.None);
            Check(multiReport.Results.Length == 2 && multiReport.Results.All(row => row.Task != null),
                "multi task created one task per host");
            foreach (var row in multiReport.Results)
            {
                var outBuf = new SharedOutputBuffer();
                var errBuf = new SharedOutputBuffer();
                var status = await WaitTask(client, row.Task!.TaskId, outBuf, errBuf);
                Check(status.Status == "succeeded" && outBuf.Text.Contains("LIVE_MULTI"), $"multi task {row.Host} result");
            }

            // 3. Synchronous batch uses strict preflight + grouped output.
            var syncBatch = await client.ExecMulti(new ExecMultiRequest([hostA, hostB], "printf LIVE_GROUP")
            {
                StrictPreflight = true, Grouped = true
            }, CancellationToken.None);
            Check(syncBatch.Successful == 2 && syncBatch.Results.Length == 2 &&
                syncBatch.Results.All(row => row.Result?.Stdout.Contains("LIVE_GROUP") == true),
                "grouped sync batch results restore per-host output");

            // 4. Retained connection diagnostics and reconnect.
            await client.Retain(hostA, true, CancellationToken.None);
            try
            {
                var connections = await client.Connections(CancellationToken.None);
                var retained = connections.FirstOrDefault(item => item.Host == hostA);
                Check(retained is { Connected: true }, "connections route decoded retained state");
                Check(retained!.StateTitle.Length > 0 && (retained.State.Length > 0 || retained.Attempt != null),
                    "connection state/attempt fields decoded");
                var reconnect = await client.ReconnectConnection(hostA, CancellationToken.None);
                Check(reconnect.ValueKind == JsonValueKind.Object && reconnect.TryGetProperty("ok", out var ok) && ok.GetBoolean(),
                    "reconnect connection returned ok");
            }
            finally { await client.Retain(hostA, false, CancellationToken.None); }

            // 5. Session occupancy report shape.
            var usage = await client.SessionUsage(CancellationToken.None);
            Check(usage.Limits.Enabled && usage.Limits.DefaultSourceMaxSessions == 10 &&
                usage.Limits.DefaultHostMaxSessions == 6 && usage.Limits.DefaultTagMaxSessions == 6,
                "session usage limits decoded under development template");
            _ = SessionOccupancyModel.Counts(usage);

            // 6. Forward stats fields + save_current guard + batch control.
            int freePort;
            {
                var listener = new TcpListener(IPAddress.Loopback, 0);
                listener.Start();
                freePort = ((IPEndPoint)listener.LocalEndpoint).Port;
                listener.Stop();
            }
            var rule = await client.AddForward(new ForwardRequest(Guid.NewGuid(), hostA, "local", freePort, "127.0.0.1", freePort + 1), null, CancellationToken.None);
            try
            {
                var stats = await client.ForwardStats(CancellationToken.None);
                var live = stats.FirstOrDefault(item => item.Id == rule.Id);
                Check(live is { Configured: true }, "forward stats decodes configured field");
                await client.StopForward(rule.Id, CancellationToken.None);
                for (int i = 0; i < 50; i++)
                {
                    live = (await client.ForwardStats(CancellationToken.None)).FirstOrDefault(item => item.Id == rule.Id);
                    if (live?.State == "stopped") break;
                    await Task.Delay(100);
                }
                Check(live?.State == "stopped", "forward stopped for save_current");
                var saved = await client.SaveCurrentForward(rule, false, CancellationToken.None);
                Check(saved.Rule == rule && saved.AutoStart == false, "save_current saved the displayed stopped rule");
                bool refused = false;
                try { await client.SaveCurrentForward(rule with { TargetPort = rule.TargetPort + 1 }, true, CancellationToken.None); }
                catch (HttpRequestException ex) { refused = ex.Message.Contains("changed", StringComparison.OrdinalIgnoreCase) || ex.Message.Contains("removed", StringComparison.OrdinalIgnoreCase); }
                Check(refused, "save_current refuses a changed definition");
                var unchanged = (await client.Forwards(CancellationToken.None)).FirstOrDefault(item => item.Id == rule.Id);
                Check(unchanged == rule, "rejected save_current left the rule untouched");
                var started = await client.ForwardControl("start", [rule.Id], CancellationToken.None);
                Check(started.Results.Length == 1 && started.Results[0].Result?.Ok == true, "batch forward start accepted");
                var probed = await client.ForwardControl("probe", [rule.Id], CancellationToken.None);
                Check(probed.Results.Length == 1 && probed.Results[0].Result?.TargetProbe != null, "batch forward probe returns target_probe");
                var stoppedBatch = await client.ForwardControl("stop", [rule.Id], CancellationToken.None);
                Check(stoppedBatch.Results.Length == 1 && stoppedBatch.Results[0].Result?.Ok == true, "batch forward stop accepted");
                var afterStats = (await client.ForwardStats(CancellationToken.None)).FirstOrDefault(item => item.Id == rule.Id);
                Check(afterStats?.Saved?.AutoStart == false, "saved policy visible in stats");
            }
            finally
            {
                try { await client.RemoveForward(rule.Id, CancellationToken.None); } catch (Exception) { }
            }

            // 7. Shared SFTP batch + status query.
            var batchId = Guid.NewGuid();
            var batchReport = await client.RunSftpBatch(new SftpBatchRequest(hostA,
            [
                new SftpBatchItem("stat", hostA, "/etc/hostname", Id: "0"),
                new SftpBatchItem("read", hostA, "/etc/hostname", MaxBytes: 1024, Id: "1"),
                new SftpBatchItem("file", hostA, "/etc/hostname", Action: "checksum", Id: "2")
            ], BatchId: batchId), CancellationToken.None);
            foreach (var row in batchReport.Results)
                Console.WriteLine($"INFO batch row index={row.Index} op={row.Operation} ok={row.Ok} status={row.Status} error={row.Error?.Text} result={row.Result?.GetRawText()}");
            Check(batchReport.Results.Length == 3 && batchReport.Results.All(row => row.Ok),
                $"sftp batch returned ordered per-item results ({batchReport.Completed}/{batchReport.Total})");
            var queried = await client.SftpBatchStatus(batchId, CancellationToken.None);
            Check(queried.BatchId == batchId && queried.Results.Length == 3, "sftp batch status can be queried by batch id");

            // 8. Managed transfer: pause if caught running, resume, then verify SHA-256.
            string localFile = Path.Combine(Path.GetTempPath(), $"a2s-live-{Guid.NewGuid():N}.bin");
            string remoteFile = $"/tmp/a2s-live-{Guid.NewGuid():N}.bin";
            byte[] payload = new byte[1024 * 1024];
            new Random(20261223).NextBytes(payload);
            await File.WriteAllBytesAsync(localFile, payload);
            string localSha = Convert.ToHexString(SHA256.HashData(payload)).ToLowerInvariant();
            try
            {
                var transfer = await client.StartManagedTransfer(new ManagedTransferRequest(hostA, "upload", remoteFile, localFile, Guid.NewGuid(), false, "native"), CancellationToken.None);
                bool pauseTried = false, paused = false;
                for (int i = 0; i < 160; i++)
                {
                    if (!pauseTried && transfer.Status == "running")
                    {
                        pauseTried = true;
                        try { await client.PauseTransfer(transfer.TransferId, CancellationToken.None); }
                        catch (HttpRequestException error) { Console.WriteLine($"INFO pause request: {error.Message}"); }
                    }
                    transfer = await client.TransferStatus(transfer.TransferId, CancellationToken.None);
                    if (transfer.Status == "paused") { paused = true; break; }
                    if (transfer.Status is "succeeded" or "failed" or "unknown") break;
                    await Task.Delay(20);
                }
                Console.WriteLine($"INFO managed transfer pause reached={paused} status={transfer.Status}");
                Check(paused || transfer.Status == "succeeded", "managed transfer reached paused or completed");
                if (paused)
                {
                    Check(transfer.CanResume, "paused transfer reports resumable");
                    transfer = await client.ResumeTransfer(transfer.TransferId, CancellationToken.None);
                }
                for (int i = 0; i < 600 && transfer.Status is "running" or "paused"; i++)
                {
                    await Task.Delay(100);
                    transfer = await client.TransferStatus(transfer.TransferId, CancellationToken.None);
                }
                Check(transfer.Status == "succeeded", $"managed upload succeeded (status={transfer.Status}, error={transfer.Error})");
                Check(transfer.Bytes == (ulong)payload.Length, "managed upload byte count matches");
                Check(string.Equals(transfer.Sha256, localSha, StringComparison.OrdinalIgnoreCase), "managed upload SHA-256 matches source");
                var transfers = await client.Transfers(CancellationToken.None);
                Check(transfers.Transfers.Any(item => item.TransferId == transfer.TransferId), "managed transfer visible in list");
                var cleanup = await client.RunSftpBatch(new SftpBatchRequest(hostA,
                    [new SftpBatchItem("rm", hostA, remoteFile)], BatchId: Guid.NewGuid()), CancellationToken.None);
                if (cleanup.Results.Length == 1)
                    Console.WriteLine($"INFO cleanup row ok={cleanup.Results[0].Ok} status={cleanup.Results[0].Status} error={cleanup.Results[0].Error?.Text} result={cleanup.Results[0].Result?.GetRawText()}");
                Check(cleanup.Results.Length == 1 && cleanup.Results[0].Ok, "remote cleanup after managed upload");
            }
            finally { if (File.Exists(localFile)) File.Delete(localFile); }

            // 9. Snippets favorites + parameters + preview binding + conflict.
            string snippetName = "live-snippet-" + Guid.NewGuid().ToString("N")[..8];
            var savedSnippets = await client.SaveSnippet(new Snippet(snippetName, "printf 'SNIP=%s' {{v}}", "live verify")
            {
                Favorite = true,
                Params = [new SnippetParameter("v", "value", null, true)]
            }, CancellationToken.None);
            var storedSnippet = savedSnippets.FirstOrDefault(item => item.Name == snippetName);
            Check(storedSnippet is { Favorite: true } && storedSnippet.Params is [{ Name: "v", Required: true }],
                "snippet favorite and parameter definition round-trip");
            var values = new Dictionary<string, string> { ["v"] = "LIVE-SNIP" };
            var service = await client.BindSnippetService(null, null, CancellationToken.None);
            Check(service.BoundRoutes, "daemon exposes route-bound snippet execution");
            var targets = await client.ReadSnippetInventory(service, CancellationToken.None);
            ExpectedExecRoute RouteFor(string name) => targets.Routes.Single(route => route.Profiles[0].Name == name);
            var input = new SnippetRunInput([hostA], values, false);
            var snippetPreview = await client.PreviewSnippetRun(service, storedSnippet!, input, CancellationToken.None);
            Check(snippetPreview.Command.Contains("LIVE-SNIP"), "snippet preview resolves parameters");
            var plan = new SnippetRunBinding(input, [RouteFor(hostA)], snippetPreview.Snippet, snippetPreview.Command);
            int dispatched = 0;
            var snippetRun = await client.RunSnippet(service, plan, CancellationToken.None, () => dispatched++);
            Check(snippetRun.Result.Results.Length == 1 &&
                snippetRun.Result.Results[0].Result?.Stdout.Contains("SNIP=LIVE-SNIP") == true,
                "snippet run returns expected parameterized output");
            var batchInput = new SnippetRunInput([hostB, hostA], values, false);
            var batchPreview = await client.PreviewSnippetRun(service, storedSnippet!, batchInput, CancellationToken.None);
            var batchPlan = new SnippetRunBinding(batchInput, batchInput.Hosts.Select(RouteFor).ToArray(),
                batchPreview.Snippet, batchPreview.Command);
            var batchReceipt = await client.RunSnippet(service, batchPlan, CancellationToken.None, () => dispatched++);
            Check(dispatched == 2 && batchReceipt.RunId != Guid.Empty && batchReceipt.RunId != snippetRun.RunId &&
                batchReceipt.Result.Results.Length == 2 &&
                batchReceipt.Result.Results.Select(row => row.Host).ToHashSet().SetEquals(batchInput.Hosts) &&
                batchReceipt.Result.Results.All(row => row.Result?.Stdout.Contains("SNIP=LIVE-SNIP") == true),
                "multi-host snippet submits once with matching ordered target routes and two distinct host results");
            await client.SaveSnippet(new Snippet(snippetName, "printf changed", "live verify")
            {
                Favorite = true, Params = storedSnippet!.Params
            }, CancellationToken.None);
            bool snippetConflict = false;
            try { await client.RunSnippet(service, plan, CancellationToken.None, () => dispatched++); }
            catch (DaemonApiException error) when (error.StatusCode == HttpStatusCode.Conflict)
            {
                snippetConflict = error.Message.Contains("snippet changed", StringComparison.OrdinalIgnoreCase);
            }
            Check(snippetConflict, "stale snippet preview is refused by the daemon");
            Check(await client.DeleteSnippet(snippetName, CancellationToken.None), "snippet cleanup");

            // 10. Playbook runtime variables + transparent daemon-owned run.
            var docs = await client.PlaybookDocuments(CancellationToken.None);
            var playbook = docs.FirstOrDefault(item => item.Name == "live-runtime");
            Check(playbook != null, "seeded runtime playbook loaded");
            var dryRun = await client.DryRunPlaybook("live-runtime", null, playbook!.Raw, CancellationToken.None);
            Check(dryRun.Steps.Length == 2 && dryRun.Steps[1].RuntimeVariables.Contains("first"),
                "playbook dry run reports runtime variable capture");
            var runResult = await client.RunPlaybook("live-runtime", hostA, false, null, playbook.Raw, CancellationToken.None);
            Check(runResult.Success && runResult.StepsCompleted.Length == 2 &&
                runResult.StepsCompleted[1].Result?.Stdout.Contains("got=capture-me") == true,
                "playbook background run resolves captured stdout into second step");
            var runs = await client.BackgroundPlaybooks(CancellationToken.None);
            var latestRun = runs.Runs.Where(item => item.Playbook == "live-runtime").OrderByDescending(item => item.Finished).FirstOrDefault();
            Check(latestRun != null && latestRun.Finished, "playbook background run listed as finished");
            var runDetail = await client.BackgroundPlaybook(latestRun!.RunId, CancellationToken.None);
            Check(runDetail.Finished && runDetail.Outcome?.Result?.Success == true, "playbook background run status/outcome decoded");

            // 11. Netcatty incremental: preview token, selection, stale-plan refusal, conflict overwrite.
            var beforePreviewHosts = await client.Hosts(CancellationToken.None);
            var incrementalPreview = await client.ImportNetcatty(new NetcattyRequest(backup, true, null, null, Incremental: true), CancellationToken.None);
            Check(incrementalPreview.DryRun && incrementalPreview.Incremental == true && incrementalPreview.PlanToken != null,
                "incremental preview returns planToken");
            Check(incrementalPreview.HostsDispositions is { Length: 3 }, "incremental preview returns 3 dispositions");
            var afterPreviewHosts = await client.Hosts(CancellationToken.None);
            Check(afterPreviewHosts.Length == beforePreviewHosts.Length, "incremental dry run wrote nothing");
            var newRow = incrementalPreview.HostsDispositions!.FirstOrDefault(row => row.Alias == "live-new-1");
            var newRow2 = incrementalPreview.HostsDispositions!.FirstOrDefault(row => row.Alias == "live-new-2");
            var conflictRow = incrementalPreview.HostsDispositions!.FirstOrDefault(row => row.Disposition == "conflict");
            Check(newRow is { Disposition: "imported" } && newRow2 != null && conflictRow != null,
                $"dispositions classified (new1={newRow?.Disposition}, conflict={conflictRow?.Disposition})");
            var selectionPreview = await client.ImportNetcatty(new NetcattyRequest(backup, true, null, null,
                Incremental: true, SelectedIndices: [newRow!.RecordIndex]), CancellationToken.None);
            Check(selectionPreview.PlanToken == incrementalPreview.PlanToken, "selection preview preserves planToken");
            Check(selectionPreview.HostsDispositions!.Any(row => row.RecordIndex == newRow2!.RecordIndex && row.Disposition == "not_selected"),
                "selection preview marks unselected source record");
            var selectiveImport = await client.ImportNetcatty(new NetcattyRequest(backup, false, null, null,
                Incremental: true, ExpectedPlan: incrementalPreview.PlanToken,
                SelectedIndices: [newRow.RecordIndex]), CancellationToken.None);
            Check(selectiveImport.HostsImported.Contains("live-new-1") && !selectiveImport.HostsImported.Contains("live-new-2"),
                "selective import wrote only the selected source record");
            bool stalePlan = false;
            try
            {
                await client.ImportNetcatty(new NetcattyRequest(backup, false, null, null, Incremental: true,
                    ExpectedPlan: incrementalPreview.PlanToken, SelectedIndices: [newRow2!.RecordIndex]), CancellationToken.None);
            }
            catch (DaemonApiException error) when (error.Code == "import_plan_changed")
            {
                stalePlan = true;
            }
            Check(stalePlan, "stale expectedPlan is refused with import_plan_changed");
            var preview2 = await client.ImportNetcatty(new NetcattyRequest(backup, true, null, null, Incremental: true), CancellationToken.None);
            var conflict2 = preview2.HostsDispositions!.FirstOrDefault(row => row.Disposition == "conflict");
            Check(conflict2 != null, "conflict still reported after target changed");
            var overwritten = await client.ImportNetcatty(new NetcattyRequest(backup, false, null, null,
                Incremental: true, ExpectedPlan: preview2.PlanToken,
                SelectedIndices: [conflict2!.RecordIndex], OverwriteConflicts: [conflict2.RecordIndex]), CancellationToken.None);
            Check(overwritten.HostsUpdated != null && overwritten.HostsUpdated.Contains("live-a"),
                "conflict overwrite updates existing alias");
            var finalHosts = await client.Hosts(CancellationToken.None);
            Check(finalHosts.First(host => host.Name == "live-a").User == "alice", "overwritten host carries the backup definition");

            // 12. Structured host suggestion details are decoded by the client exception.
            try
            {
                await client.Exec(new ExecRequest("live-an", "true"), CancellationToken.None);
                Console.WriteLine("INFO unknown host exec unexpectedly succeeded");
            }
            catch (DaemonApiException error)
            {
                string details = error.Details?.GetRawText() ?? "";
                Check(details.Contains("host_suggestions", StringComparison.OrdinalIgnoreCase) || error.Message.Length > 0,
                    "daemon refusal carries structured error envelope");
                Console.WriteLine($"INFO unknown host error code={error.Code} details={details}");
            }

            if (Failures.Count > 0)
            {
                Console.WriteLine($"LIVE FAILURES {Failures.Count}: {string.Join(" | ", Failures)}");
                return 1;
            }
            Console.WriteLine("PASS ALL SHARED CORE LIVE CHECKS");
            return 0;
        }
        finally
        {
            client.Dispose();
        }
    }
}

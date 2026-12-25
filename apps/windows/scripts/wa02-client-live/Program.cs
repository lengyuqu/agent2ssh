using System.Net.Http.Headers;
using System.Reflection;
using System.Text.Json;
using Agent2SSHNative;

// Test-only construction: route the real Windows client through the fault proxy
// while keeping the real daemon's PID/config identity and authentication.
string Required(string key) => Environment.GetEnvironmentVariable(key) ?? throw new InvalidOperationException($"Missing {key}");
var endpoint = new Uri(Required("WA02_PROXY"));
var statusText = JsonSerializer.Serialize(new { record = new { pid = int.Parse(Required("WA02_PID")) }, config_dir = Required("WA02_CONFIG") });
using var status = JsonDocument.Parse(statusText);
var ctor = typeof(DaemonClient).GetConstructor(BindingFlags.NonPublic | BindingFlags.Instance, null,
    [typeof(Uri), typeof(JsonElement), typeof(string)], null) ?? throw new MissingMethodException("DaemonClient constructor");
using var client = (DaemonClient)ctor.Invoke([endpoint, status.RootElement, "0.6.0"]);
foreach (string name in new[] { "http", "managementHttp", "filesHttp" })
{
    var field = typeof(DaemonClient).GetField(name, BindingFlags.NonPublic | BindingFlags.Instance) ?? throw new MissingFieldException(name);
    ((HttpClient)field.GetValue(client)!).DefaultRequestHeaders.Authorization = new AuthenticationHeaderValue("Bearer", Required("WA02_TOKEN"));
}
await client.Verify(CancellationToken.None);
string playbookName = Environment.GetEnvironmentVariable("WA02_DENIED_RUN") == "1" ? "wa02-denied" : "wa02-live";
var document = (await client.PlaybookDocuments(CancellationToken.None)).Single(item => item.Name == playbookName);
if (playbookName == "wa02-denied")
{
    try
    {
        await client.RunPlaybook(document.Name, "wa02", false, new Dictionary<string, string>(), document.Raw, CancellationToken.None);
        throw new InvalidOperationException("Rejected approval unexpectedly succeeded");
    }
    catch (PlaybookRunFinishedException error) when (error.Message.Contains("run_id="))
    {
        Console.WriteLine("PASS rejected approval is a known terminal failure with its run_id");
        return;
    }
}
if (Environment.GetEnvironmentVariable("WA02_CANCEL_DURING_POLL") == "1")
{
    using var cancel = new CancellationTokenSource(TimeSpan.FromSeconds(3));
    try
    {
        await client.RunPlaybook(document.Name, "wa02", false, new Dictionary<string, string>(), document.Raw, cancel.Token);
        throw new InvalidOperationException("A delayed status read unexpectedly completed");
    }
    catch (IOException error) when (System.Text.RegularExpressions.Regex.IsMatch(error.Message, @"run_id=[0-9a-f-]{36}"))
    {
        Console.WriteLine("PASS cancellation preserves the original run_id in the unknown outcome");
        return;
    }
}
var result = await client.RunPlaybook(document.Name, "wa02", false, new Dictionary<string, string>(), document.Raw, CancellationToken.None);
if (!result.Success || result.StepsCompleted.Length != 2) throw new InvalidOperationException("Windows client did not recover the completed run");
Console.WriteLine("PASS Windows DaemonClient recovered the original run after the start response was dropped");

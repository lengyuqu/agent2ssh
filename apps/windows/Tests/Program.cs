using Agent2SSHNative;

try
{
    if (args is ["--webdav-contract"])
    {
        AutoBackupTests.Verify();
        WebDavQuickSyncTests.Verify();
        WebDavDatasetTests.Verify();
        return 0;
    }
    if (args is ["--webdav-v2-live", var datasetDaemon, var datasetCli, var datasetPython, var datasetFixture])
    {
        await WebDavDatasetTests.Live(datasetDaemon, datasetCli, datasetPython, datasetFixture);
        return 0;
    }
    if (args is ["--approval-contract"])
    {
        ApprovalInteractionTests.Verify();
        return 0;
    }
    if (args is ["--terminal-credential-contract"])
    {
        await TerminalCredentialTests.Verify();
        return 0;
    }
    if (args is ["--privilege-contract"])
    {
        await DesktopPrivilegeTests.Verify();
        return 0;
    }
    if (args is ["--host-context-live", var hostContextDaemon])
    {
        await HostContextLiveTests.Verify(hostContextDaemon);
        return 0;
    }
    if (args is ["--host-context-windows", var windowsDaemon])
    {
        await HostContextLiveTests.Verify(windowsDaemon, nativeWindows: true);
        return 0;
    }
    if (args is ["--host-context-contract"])
    {
        await HostContextTests.Verify();
        ThirdBatchPaletteTests.Run();
        RegisteredPaletteTests.Verify();
        return 0;
    }
    if (args is ["--host-privilege-live"])
    {
        await HostPrivilegeLiveTests.Verify();
        return 0;
    }
    var info = Ghostty.Inspect();
    Console.WriteLine($"Ghostty VT {info.Version} {info.Path}");
    if (args is ["--pty" or "--pty-view", var tools])
        return await PtyTests.Run(tools, args[0] == "--pty-view");
    await LocalShellTests.Verify();
    Replay.Verify();
    Interactions.Verify();
    LayoutTests.Verify();
    AppearanceThemeTests.Verify();
    HostDirectoryTests.Verify();
    HostNavigationTests.Verify();
    HostFilesTests.Verify();
    HostSortTests.Verify();
    TunnelFilterTests.Verify();
    Console.WriteLine("PASS B12 host files, sort and tunnel filter models");
    TopologyTests.Verify();
    TopologyNavigationTests.Verify();
    PingNavigationTests.Verify();
    HostReferenceTests.Verify();
    RegisteredConnectionTests.Verify();
    TerminalTabOrderTests.Verify();
    RegisteredDirectoryTests.Verify();
    RegisteredActivityTests.Verify();
    RegisteredNotificationTests.Verify();
    RegisteredCredentialsTests.Verify();
    Console.WriteLine("PASS B18 registered notifications and credentials");
    RegisteredOperationsTests.Verify();
    RegisteredOverviewTests.Verify();
    Console.WriteLine("PASS B19 registered operation targets and live overview models");
    RegisteredOverviewRouteTests.Verify();
    RegisteredWorkspaceTests.Verify();
    Console.WriteLine("PASS B19 workspace and host reveal guards");
    RegisteredTerminalTests.Verify();
    Console.WriteLine("PASS B18 registered PTY route and reuse checks");
    AutoBackupTests.Verify();
    Console.WriteLine("PASS B17 auto backup scheduling and preference isolation");
    WebDavDatasetTests.Verify();
    RegisteredTeamTests.Verify();
    RegisteredSyncTests.Verify();
    Console.WriteLine("PASS B17 team and sync models");
    RegisteredFilesTests.Verify();
    RegisteredPaletteTests.Verify();
    RegisteredManagementTests.Verify();
    Console.WriteLine("PASS B16 registered tool catalog, management and settings");
    Console.WriteLine("PASS B15 SSH tab order, registered directory and activity models");
    RegisteredKeyTests.Verify();
    WebDavQuickSyncTests.Verify();
    Console.WriteLine("PASS B14 registered connection, key reference and WebDAV quick sync models");
    Console.WriteLine("PASS B13 key and proxy reference bindings");
    Console.WriteLine("PASS B13 topology and Ping navigation bindings");
    TunnelBatchTests.Verify();
    WorkspaceTests.Verify();
    FeatureTests.Verify();
    WuxAExecutionTests.Verify();
    LocalEnvironmentCaptureTests.Verify();
    RemoteEnvironmentTests.Verify();
    RemoteContainerTests.Verify();
    ExecutionInputTests.Verify();
    RegisteredSettingsTests.Verify();
    ApprovalRewriteTests.Verify();
    ApprovalInteractionTests.Verify();
    await DesktopPrivilegeTests.Verify();
    WuxCFileLayoutTests.Verify();
    IndependentFilesTests.Verify();
    IndependentDragTests.Verify();
    IndependentEditorTests.Verify();
    Console.WriteLine("B11 approval interactions, independent editor and drag models passed.");
    Console.WriteLine("PASS independent file selection, operation binding and preview checks");
    DirectoryMergeTests.Verify();
    Console.WriteLine("PASS terminal directory merge plans and wire conditions");
    TerminalTransferTests.Verify();
    FileBrowserTests.Verify();
    AdvancedSftpTests.Verify();
    LifecycleTests.Verify();
    ManagedFileBatchTests.Verify();
    CommandTests.Verify();
    B3ReviewTests.Verify();
    SnippetEditorTests.Verify();
    OverviewTests.Verify();
    ServiceMonitorTests.Verify();
    ApprovalPolicyTests.Verify();
    return 0;
}
catch (Exception error)
{
    Console.Error.WriteLine(error);
    return 1;
}

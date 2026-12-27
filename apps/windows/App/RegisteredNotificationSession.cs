using System;
using System.Runtime.InteropServices;

namespace Agent2SSHNative;

internal static class RegisteredNotificationSession
{
    private const int CurrentSession = -1;
    private const int SessionInfoEx = 25;
    private const int Active = 0;
    private const int Unlocked = 1;

    internal static void RequireUnlocked()
    {
        if (!WTSQuerySessionInformation(IntPtr.Zero, CurrentSession, SessionInfoEx, out var buffer, out var length))
            throw new RegisteredNotificationException(RegisteredNotificationProblem.Locked);
        try
        {
            // WTSINFOEXW begins with the info level and an eight-byte-aligned
            // union on this app's x64 target. The level-1 prefix is session ID,
            // connection state and the Windows session lock flag.
            if (length < Marshal.SizeOf<SessionInfo>() || Marshal.PtrToStructure<SessionInfo>(buffer) is not
                { Level: 1, State: Active, Flags: Unlocked })
                throw new RegisteredNotificationException(RegisteredNotificationProblem.Locked);
        }
        finally { WTSFreeMemory(buffer); }
    }

    [StructLayout(LayoutKind.Explicit, Size = 20)]
    private struct SessionInfo
    {
        [FieldOffset(0)] public int Level;
        [FieldOffset(12)] public int State;
        [FieldOffset(16)] public int Flags;
    }

    [DllImport("wtsapi32.dll", EntryPoint = "WTSQuerySessionInformationW", ExactSpelling = true)]
    [return: MarshalAs(UnmanagedType.Bool)]
    private static extern bool WTSQuerySessionInformation(IntPtr server, int session, int infoClass,
        out IntPtr buffer, out int byteCount);

    [DllImport("wtsapi32.dll", ExactSpelling = true)]
    private static extern void WTSFreeMemory(IntPtr buffer);
}

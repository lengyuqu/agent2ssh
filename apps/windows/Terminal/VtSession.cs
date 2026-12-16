using System;
using System.Buffers;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
using static Agent2SSHNative.Ghostty;

namespace Agent2SSHNative;

internal static unsafe partial class Ghostty
{
    [LibraryImport(Library)] internal static partial int ghostty_terminal_set(nint vt, int option, void* value);
    [LibraryImport(Library)] internal static partial int ghostty_terminal_get(nint vt, int data, void* value);
    [LibraryImport(Library)] internal static partial int ghostty_terminal_resize(nint vt, ushort cols, ushort rows, uint cellWidth, uint cellHeight);
}

internal sealed unsafe partial class VtSession : IDisposable
{
    // Ghostty invokes WRITE_PTY synchronously, possibly more than once per call.
    // Root only this sink, never the owning session. No VT or transport reentry.
    private sealed class Output
    {
        internal readonly ArrayBufferWriter<byte> Buffer = new();
        internal Exception? Error;

        internal byte[] Take()
        {
            try
            {
                if (Error != null)
                    throw new InvalidOperationException("WRITE_PTY failed", Error);
                return Buffer.WrittenSpan.ToArray();
            }
            finally
            {
                Buffer.Clear();
                Error = null;
            }
        }
    }

    [UnmanagedCallersOnly]
    private static void WritePty(nint terminal, nint user, byte* data, nuint length)
    {
        var sink = (Output)GCHandle.FromIntPtr(user).Target!;
        try
        {
            sink.Buffer.Write(new ReadOnlySpan<byte>(data, checked((int)length)));
        }
        catch (Exception error)
        {
            sink.Error = error;
        }
    }

    private sealed class TerminalHandle : SafeHandleZeroOrMinusOneIsInvalid
    {
        private GCHandle user;
        internal nint RenderState, Iterator;

        internal TerminalHandle(ushort cols, ushort rows, Output sink) : base(true)
        {
            Check(Create(0, out nint vt, cols, rows), "创建终端");
            SetHandle(vt);
            try
            {
                user = GCHandle.Alloc(sink);
                Check(ghostty_terminal_set(vt, 1, (void*)GCHandle.ToIntPtr(user)), "USERDATA");
                Check(ghostty_terminal_set(vt, 2, (delegate* unmanaged<nint, nint, byte*, nuint, void>)&WritePty), "WRITE_PTY");
            }
            catch
            {
                Dispose();
                throw;
            }
        }

        protected override bool ReleaseHandle()
        {
            if (Iterator != 0) ghostty_render_state_row_iterator_free(Iterator);
            if (RenderState != 0) ghostty_render_state_free(RenderState);
            Free(handle);
            if (user.IsAllocated) user.Free();
            return true;
        }
    }

    private readonly Output output = new();
    private readonly TerminalHandle handle;

    internal VtSession(ushort cols, ushort rows) => handle = new(cols, rows, output);

    // The private handle is also the monitor, keeping it live and excluding
    // Dispose for the entire lifetime of every borrowed pointer.
    private nint Terminal
    {
        get
        {
            ObjectDisposedException.ThrowIf(handle.IsClosed, this);
            return handle.DangerousGetHandle();
        }
    }

    internal byte[] Feed(ReadOnlySpan<byte> data)
    {
        lock (handle)
        {
            fixed (byte* p = data)
                Write(Terminal, p, (nuint)data.Length);
            return output.Take();
        }
    }

    internal byte[] Resize(ushort cols, ushort rows, uint cellWidth, uint cellHeight)
    {
        lock (handle)
        {
            int result = ghostty_terminal_resize(Terminal, cols, rows, cellWidth, cellHeight);
            byte[] reply = output.Take();
            Check(result, "resize");
            return reply;
        }
    }

    public void Dispose()
    {
        lock (handle) handle.Dispose();
    }
}

using System;
using System.Buffers;
using System.Runtime.InteropServices;
using System.Text;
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

    private sealed class Context(Output output, TerminalCommandJournal journal)
    {
        internal readonly Output Output = output;
        internal readonly TerminalCommandJournal Journal = journal;
    }

    [UnmanagedCallersOnly]
    private static void WritePty(nint terminal, nint user, byte* data, nuint length)
    {
        var context = (Context)GCHandle.FromIntPtr(user).Target!;
        try
        {
            context.Output.Buffer.Write(new ReadOnlySpan<byte>(data, checked((int)length)));
        }
        catch (Exception error)
        {
            context.Output.Error = error;
        }
    }

    // Callbacks must never reenter Ghostty terminal APIs. Only copy borrowed strings
    // into the managed journal queue; anchors are sampled in AfterWrite outside the callback.
    [UnmanagedCallersOnly]
    private static void SemanticPromptCallback(nint terminal, nint user, SemanticPrompt* evt)
    {
        if (evt == null) return;
        try
        {
            var context = (Context)GCHandle.FromIntPtr(user).Target!;
            string? command = evt->CommandPtr != 0 && evt->CommandLen is > 0 and <= 65_536
                ? Encoding.UTF8.GetString((byte*)evt->CommandPtr, (int)evt->CommandLen) : null;
            context.Journal.Capture(evt->Kind, evt->PromptKind, command,
                evt->HasExitCode != 0 ? evt->ExitCode : null);
        }
        catch { /* Never throw across an unmanaged callback. */ }
    }

    [UnmanagedCallersOnly]
    private static void ResetCallback(nint terminal, nint user)
    {
        try
        {
            var context = (Context)GCHandle.FromIntPtr(user).Target!;
            context.Journal.CaptureReset();
        }
        catch { /* Never throw across an unmanaged callback. */ }
    }

    private sealed class TerminalHandle : SafeHandleZeroOrMinusOneIsInvalid
    {
        private GCHandle user;
        internal nint RenderState, Iterator;

        internal TerminalHandle(ushort cols, ushort rows, Context context) : base(true)
        {
            Check(Create(0, out nint vt, cols, rows), "创建终端");
            SetHandle(vt);
            try
            {
                user = GCHandle.Alloc(context);
                nint data = GCHandle.ToIntPtr(user);
                Check(ghostty_terminal_set(vt, 1, (void*)data), "USERDATA");
                Check(ghostty_terminal_set(vt, 2, (void*)(delegate* unmanaged<nint, nint, byte*, nuint, void>)&WritePty), "WRITE_PTY");
                Check(ghostty_terminal_set(vt, 43, (void*)(delegate* unmanaged<nint, nint, SemanticPrompt*, void>)&SemanticPromptCallback), "SEMANTIC_PROMPT");
                Check(ghostty_terminal_set(vt, 44, (void*)(delegate* unmanaged<nint, nint, void>)&ResetCallback), "RESET");
            }
            catch
            {
                Dispose();
                throw;
            }
        }

        protected override bool ReleaseHandle()
        {
            ghostty_terminal_set(handle, 43, null);
            ghostty_terminal_set(handle, 44, null);
            ghostty_terminal_set(handle, 2, null);
            ghostty_terminal_set(handle, 1, null);
            if (Iterator != 0) ghostty_render_state_row_iterator_free(Iterator);
            if (RenderState != 0) ghostty_render_state_free(RenderState);
            Free(handle);
            if (user.IsAllocated) user.Free();
            return true;
        }
    }

    private readonly Output output = new();
    private readonly TerminalHandle handle;

    internal VtSession(ushort cols, ushort rows)
    {
        Commands = new TerminalCommandJournal();
        handle = new TerminalHandle(cols, rows, new Context(output, Commands));
    }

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
            if (!data.IsEmpty)
            {
                nint vt = Terminal;
                int offset = 0;
                fixed (byte* start = data)
                {
                    while (offset < data.Length)
                    {
                        var stop = new WriteStop { Size = (nuint)sizeof(WriteStop) };
                        int result = ghostty_terminal_vt_write_until(vt, start + offset,
                            (nuint)(data.Length - offset), OscEndBoundary, out stop);
                        if ((result != 0 && result != -4) || stop.Consumed == 0)
                        {
                            Write(vt, start + offset, (nuint)(data.Length - offset));
                            Commands.AfterWrite(this);
                            break;
                        }
                        offset += checked((int)stop.Consumed);
                        // Stop after OSC_END and sample tracked anchors before later bytes
                        // move the cursor or redraw the prompt row.
                        Commands.AfterWrite(this);
                    }
                }
            }
            Commands.AfterFeed(this);
            RemoveInvalidatedFolds(false);
            return output.Take();
        }
    }

    internal byte[] Resize(ushort cols, ushort rows, uint cellWidth, uint cellHeight)
    {
        lock (handle)
        {
            bool sizeChanged = Get<ushort>(Data.Columns) != cols || Get<ushort>(Data.Rows) != rows;
            if (sizeChanged) RemoveInvalidatedFolds(true);
            int result = ghostty_terminal_resize(Terminal, cols, rows, cellWidth, cellHeight);
            byte[] reply = output.Take();
            Check(result, "resize");
            if (sizeChanged)
            {
                Commands.AnchorsChanged(this);
                Commands.RefreshFoldWatches(this);
                RemoveInvalidatedFolds(false);
                Commands.AfterFeed(this);
            }
            return reply;
        }
    }

    public void Dispose()
    {
        lock (handle)
        {
            Commands.ReleaseAnchors();
            handle.Dispose();
        }
    }
}

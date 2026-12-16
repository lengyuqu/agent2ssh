using System;
using System.Runtime.InteropServices;
using static Agent2SSHNative.Ghostty;

namespace Agent2SSHNative;

internal enum VtKey
{
    A = 20, C = 22, Z = 45, Backspace = 53, Enter = 58, Tab = 64,
    Delete = 68, End = 69, Home = 71, Insert, PageDown, PageUp,
    Down, Left, Right, Up, Escape = 120, F1 = 121
}

internal static unsafe partial class Ghostty
{
    // vt/{modes,mouse/encoder,mouse/event,io,paste}.h. C bool is one byte.
    [StructLayout(LayoutKind.Sequential)]
    internal struct Mode { internal ushort Number; internal byte Value; }
    internal struct MouseSize
    {
        internal nuint Size;
        internal uint Width, Height, CellWidth, CellHeight, Top, Bottom, Right, Left;
    }
    internal struct Position { internal float X, Y; }
    [StructLayout(LayoutKind.Sequential)]
    internal struct Writer
    {
        internal delegate* unmanaged<void*, byte*, nuint, byte> Write;
        internal void* User;
    }
    internal struct PasteRequest
    {
        internal nuint Size;
        internal int Location, Source;
        internal Utf8* Mimes;
        internal nuint Count;
        internal delegate* unmanaged<void*, Utf8, Writer, byte> Read;
        internal void* User;
        internal byte AllowUnsafe;
    }

    [LibraryImport(Library)] internal static partial int ghostty_key_encoder_new(nint allocator, out nint encoder);
    [LibraryImport(Library)] internal static partial void ghostty_key_encoder_free(nint encoder);
    [LibraryImport(Library)] internal static partial int ghostty_key_encoder_set_from_terminal(nint encoder, nint vt);
    [LibraryImport(Library)] internal static partial int ghostty_key_encoder_encode(nint encoder, nint e, byte* buf, nuint len, out nuint written);
    [LibraryImport(Library)] internal static partial int ghostty_key_event_new(nint allocator, out nint e);
    [LibraryImport(Library)] internal static partial void ghostty_key_event_free(nint e);
    [LibraryImport(Library)] internal static partial int ghostty_key_event_set_action(nint e, int action);

    [LibraryImport(Library)] internal static partial int ghostty_mouse_encoder_new(nint allocator, out nint encoder);
    [LibraryImport(Library)] internal static partial void ghostty_mouse_encoder_free(nint encoder);
    [LibraryImport(Library)] internal static partial int ghostty_mouse_encoder_set_from_terminal(nint encoder, nint vt);
    [LibraryImport(Library)] internal static partial int ghostty_mouse_encoder_encode(nint encoder, nint e, byte* buf, nuint len, out nuint written);
    [LibraryImport(Library)] internal static partial int ghostty_mouse_event_new(nint allocator, out nint e);
    [LibraryImport(Library)] internal static partial void ghostty_mouse_event_free(nint e);
    [LibraryImport(Library)] internal static partial int ghostty_mouse_event_set_action(nint e, int action);
    [LibraryImport(Library)] internal static partial int ghostty_key_event_set_key(nint e, VtKey key);
    [LibraryImport(Library)] internal static partial int ghostty_key_event_set_mods(nint e, ushort mods);
    [LibraryImport(Library)] internal static partial int ghostty_key_event_set_unshifted_codepoint(nint e, uint codepoint);
    [LibraryImport(Library)] internal static partial int ghostty_mouse_encoder_set(nint encoder, int option, in MouseSize size);
    [LibraryImport(Library)] internal static partial int ghostty_mouse_event_set_position(nint e, Position position);
    [LibraryImport(Library)] internal static partial int ghostty_mouse_event_set_button(nint e, int button);
    [LibraryImport(Library)] internal static partial int ghostty_focus_encode(int focus, byte* buf, nuint len, out nuint written);
    [LibraryImport(Library)] internal static partial int ghostty_terminal_paste(nint vt, in PasteRequest request, out byte pasted);
}

internal sealed unsafe partial class VtSession
{
    internal byte[] Key(VtKey key, bool ctrl = false, bool shift = false, bool alt = false)
    {
        lock (handle)
        {
            nint e = 0;
            Check(ghostty_key_encoder_new(0, out nint encoder), "key encoder");
            try
            {
                Check(ghostty_key_encoder_set_from_terminal(encoder, Terminal), "key mode");
                Check(ghostty_key_event_new(0, out e), "key event");
                Check(ghostty_key_event_set_action(e, 1), "press");
                Check(ghostty_key_event_set_key(e, key), "key");
                ushort mods = (ushort)((shift ? 1 : 0) | (ctrl ? 2 : 0) | (alt ? 4 : 0));
                Check(ghostty_key_event_set_mods(e, mods), "mods");
                if (key is >= VtKey.A and <= VtKey.Z)
                    Check(ghostty_key_event_set_unshifted_codepoint(e, (uint)('a' + (key - VtKey.A))), "codepoint");
                byte* buf = stackalloc byte[128];
                Check(ghostty_key_encoder_encode(encoder, e, buf, 128, out nuint n), "encode key");
                return new ReadOnlySpan<byte>(buf, (int)n).ToArray();
            }
            finally
            {
                if (e != 0) ghostty_key_event_free(e);
                ghostty_key_encoder_free(encoder);
            }
        }
    }

    internal byte[] LeftButton(bool down, float x, float y, uint cellWidth, uint cellHeight)
    {
        lock (handle)
        {
            var size = new MouseSize
            {
                Size = (nuint)sizeof(MouseSize),
                Width = checked(Get<ushort>(Data.Columns) * cellWidth),
                Height = checked(Get<ushort>(Data.Rows) * cellHeight),
                CellWidth = cellWidth,
                CellHeight = cellHeight
            };
            nint e = 0;
            Check(ghostty_mouse_encoder_new(0, out nint encoder), "mouse encoder");
            try
            {
                Check(ghostty_mouse_encoder_set_from_terminal(encoder, Terminal), "mouse mode");
                Check(ghostty_mouse_encoder_set(encoder, 3, size), "mouse size");
                Check(ghostty_mouse_event_new(0, out e), "mouse event");
                Check(ghostty_mouse_event_set_action(e, down ? 0 : 1), "mouse action");
                Check(ghostty_mouse_event_set_button(e, 1), "left button");
                Check(ghostty_mouse_event_set_position(e, new Position { X = x, Y = y }), "position");
                byte* buf = stackalloc byte[128];
                Check(ghostty_mouse_encoder_encode(encoder, e, buf, 128, out nuint n), "encode mouse");
                return new ReadOnlySpan<byte>(buf, (int)n).ToArray();
            }
            finally
            {
                if (e != 0) ghostty_mouse_event_free(e);
                ghostty_mouse_encoder_free(encoder);
            }
        }
    }

    internal byte[] Focus(bool gained)
    {
        lock (handle)
        {
            if (Get(Data.Mode, new Mode { Number = 1004 }).Value == 0) return [];
            byte* buf = stackalloc byte[3];
            Check(ghostty_focus_encode(gained ? 0 : 1, buf, 3, out nuint n), "focus");
            return new ReadOnlySpan<byte>(buf, (int)n).ToArray();
        }
    }

    [UnmanagedCallersOnly]
    private static byte ReadText(void* user, Utf8 mime, Writer writer)
    {
        var text = (Utf8*)user;
        return writer.Write(writer.User, text->Ptr, text->Length);
    }

    // All MIME data is borrowed for the duration of this synchronous call.
    // A rejected paste is distinct from a successful paste of zero bytes.
    internal byte[]? Paste(ReadOnlySpan<byte> text)
    {
        lock (handle)
            fixed (byte* type = "text/plain"u8, p = text)
            {
                var mime = new Utf8 { Ptr = type, Length = 10 };
                var data = new Utf8 { Ptr = p, Length = (nuint)text.Length };
                var request = new PasteRequest
                {
                    Size = (nuint)sizeof(PasteRequest),
                    Source = 1,
                    Mimes = &mime,
                    Count = 1,
                    Read = &ReadText,
                    User = &data
                };
                int status = ghostty_terminal_paste(Terminal, request, out byte pasted);
                byte[] bytes = output.Take();
                if (status == -7) return null; // GHOSTTY_REJECTED
                Check(status, "paste");
                return pasted != 0 ? bytes : [];
            }
    }
}

using System;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using Windows.ApplicationModel.DataTransfer;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private const int ClipboardCannotOpen = unchecked((int)0x800401D0);
    private static readonly TimeSpan ClipboardRetryDelay = TimeSpan.FromMilliseconds(60);
    private const int ClipboardAttempts = 5;

    [DllImport("user32.dll", ExactSpelling = true)]
    private static extern uint GetClipboardSequenceNumber();

    // Used for the command palette, setup prompts and file preview selections. Terminal output
    // and command blocks retain their separate redaction and clipboard checks.
    private static async Task<uint?> PublishClipboardText(string text, Func<bool> current, uint? expectedSequence = null)
    {
        uint sequence = expectedSequence ?? GetClipboardSequenceNumber();
        // Defer until the key or RichEdit copy event has returned. The control may still own the clipboard.
        await Task.Yield();
        if (!current()) return null;
        var package = new DataPackage();
        package.SetText(text);
        bool set = false, flushed = false;

        for (int attempt = 0; attempt < ClipboardAttempts; attempt++)
        {
            if (!current()) return null;
            if (GetClipboardSequenceNumber() != sequence) return null;
            try
            {
                // Once Windows accepted the write, never set it again while finishing the copy.
                if (!set)
                {
                    set = Clipboard.SetContentWithOptions(package, null);
                    if (set) sequence = GetClipboardSequenceNumber();
                }
                if (set)
                {
                    if (!current()) return null;
                    Clipboard.Flush();
                    flushed = true;
                    sequence = GetClipboardSequenceNumber();
                    break;
                }
            }
            catch (Exception error) when (error.HResult == ClipboardCannotOpen) { }
            if (attempt + 1 < ClipboardAttempts) await Task.Delay(ClipboardRetryDelay);
        }
        return flushed && current() && GetClipboardSequenceNumber() == sequence ? sequence : null;
    }
}

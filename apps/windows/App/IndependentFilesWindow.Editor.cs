using System;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    internal IndependentEditorExitState? IndependentEditorState => independentFiles?.EditorState;
    internal void ActivateIndependentEditor() => independentFiles?.ActivateEditor();
}

internal sealed partial class IndependentFilesWindow
{
    private IndependentEditorWindow? editor;
    private IndependentFilesPane? editorPane;
    private IndependentEditorTarget? editorTarget;

    internal IndependentEditorExitState? EditorState => editor?.State;
    internal void ActivateEditor() => editor?.Activate();

    internal void OpenEditor(IndependentFilesPane pane, IndependentEditorTarget target)
    {
        if (closed) return;
        if (editor != null)
        {
            if (editorTarget != target)
                status.Text = "请先完成或关闭当前文本编辑器。";
            editor.Activate();
            return;
        }

        bool InstanceCurrent() => !closed && ReferenceEquals(target.Location.Client, CurrentDaemon);
        var opened = new IndependentEditorWindow(target, InstanceCurrent);
        editor = opened;
        editorPane = pane;
        editorTarget = target;
        opened.Closed += (_, _) =>
        {
            if (!ReferenceEquals(editor, opened)) return;
            editor = null;
            editorPane = null;
            editorTarget = null;
        };
        opened.Activate();
    }

    internal void UpdateIndependentEditorBinding(IndependentFilesPane pane)
    {
        if (ReferenceEquals(pane, editorPane))
            editor?.SetTargetCurrent(pane.CurrentLocation == editorTarget?.Location);
    }
}

using System.Threading.Tasks;
using Microsoft.UI.Xaml;

namespace Agent2SSHNative;

public sealed partial class MainWindow
{
    private ApprovalPolicyWindow? approvalPolicyWindow;
    internal DaemonClient? ApprovalPolicySource => closed || exiting ? null : client;
    internal bool CanStartApprovalPolicyOperation => !closed && !exiting && !closeDialog;
    internal Task RediscoverApprovalPolicyService() => DiscoverHosts(allowStart: false);

    internal void ShowApprovalPolicies(object sender, RoutedEventArgs e) => OpenApprovalPolicies(false);

    public void OpenApprovalPolicies(bool preview)
    {
        if (!CanStartApprovalPolicyOperation) return;
        if (approvalPolicyWindow == null)
        {
            var window = new ApprovalPolicyWindow(this);
            window.Closed += (_, _) =>
            {
                if (approvalPolicyWindow == window) approvalPolicyWindow = null;
            };
            approvalPolicyWindow = window;
        }
        approvalPolicyWindow.Open(preview);
    }
}

using System;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.Security.Principal;
using System.Windows.Forms;

internal static class MT5KillSwitchLauncher
{
    [STAThread]
    private static int Main()
    {
        string appDirectory = AppDomain.CurrentDomain.BaseDirectory;
        string scriptPath = Path.Combine(appDirectory, "data", "MT5 Kill Switch.ps1");
        if (!File.Exists(scriptPath))
        {
            ShowError("The PowerShell app was not found:" + Environment.NewLine + scriptPath);
            return 1;
        }

        try
        {
            using (WindowsIdentity identity = WindowsIdentity.GetCurrent())
            {
                WindowsPrincipal principal = new WindowsPrincipal(identity);
                if (!principal.IsInRole(WindowsBuiltInRole.Administrator))
                {
                    ProcessStartInfo elevatedStart = new ProcessStartInfo
                    {
                        FileName = Application.ExecutablePath,
                        WorkingDirectory = appDirectory,
                        UseShellExecute = true,
                        Verb = "runas"
                    };
                    Process elevatedProcess = Process.Start(elevatedStart);
                    if (elevatedProcess != null)
                    {
                        elevatedProcess.Dispose();
                    }
                    return 0;
                }
            }

            string powershellPath = Path.Combine(
                Environment.SystemDirectory,
                @"WindowsPowerShell\v1.0\powershell.exe");
            if (!File.Exists(powershellPath))
            {
                throw new FileNotFoundException("Windows PowerShell was not found.", powershellPath);
            }

            ProcessStartInfo powershellStart = new ProcessStartInfo
            {
                FileName = powershellPath,
                Arguments = "-NoProfile -ExecutionPolicy Bypass -STA -File \"" +
                    scriptPath.Replace("\"", "\\\"") + "\"",
                WorkingDirectory = appDirectory,
                UseShellExecute = false,
                CreateNoWindow = false,
                WindowStyle = ProcessWindowStyle.Normal
            };
            Process powershellProcess = Process.Start(powershellStart);
            if (powershellProcess == null)
            {
                throw new InvalidOperationException("Windows PowerShell could not be started.");
            }
            powershellProcess.Dispose();
            return 0;
        }
        catch (Win32Exception ex)
        {
            if (ex.NativeErrorCode == 1223)
            {
                return 0;
            }
            ShowError("MT5 Kill Switch could not start:" + Environment.NewLine + ex.Message);
            return 1;
        }
        catch (Exception ex)
        {
            ShowError("MT5 Kill Switch could not start:" + Environment.NewLine + ex.Message);
            return 1;
        }
    }

    private static void ShowError(string message)
    {
        MessageBox.Show(
            message,
            "MT5 Kill Switch",
            MessageBoxButtons.OK,
            MessageBoxIcon.Error);
    }
}

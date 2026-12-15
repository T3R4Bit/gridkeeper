// GridKeeper.exe: opens the GridKeeper panel (scripts\panel.ps1) without a console window.
// Built on each PC by launcher\build.ps1, so no compiled program is shipped in the repo.
using System;
using System.Diagnostics;
using System.IO;
using System.Windows.Forms;

static class Launcher
{
    [STAThread]
    static int Main()
    {
        string dir = AppDomain.CurrentDomain.BaseDirectory;
        string panel = Path.Combine(dir, @"scripts\panel.ps1");
        if (!File.Exists(panel))
        {
            MessageBox.Show("GridKeeper.exe must stay in the GridKeeper folder.\n\nNot found: " + panel, "GridKeeper");
            return 1;
        }
        try
        {
            string ps = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
            ProcessStartInfo si = new ProcessStartInfo(ps, "-NoProfile -ExecutionPolicy Bypass -STA -File \"" + panel + "\"");
            si.UseShellExecute = false;
            si.CreateNoWindow = true;
            si.WorkingDirectory = dir;
            Process.Start(si);
            return 0;
        }
        catch (Exception e)
        {
            MessageBox.Show("GridKeeper could not start:\n\n" + e.Message, "GridKeeper");
            return 1;
        }
    }
}

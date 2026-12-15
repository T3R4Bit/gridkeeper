// GridKeeper.exe: shows the logo while the panel (scripts\panel.ps1) loads, then gets out of the way.
// Built on each PC by launcher\build.ps1, so no compiled program is shipped in the repo.
// The panel also loads this file's TaskbarIdentity class, so Windows shows it as GridKeeper
// (own taskbar button, logo, pinnable) instead of as PowerShell.
using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.IO;
using System.Reflection;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows.Forms;

[assembly: AssemblyTitle("GridKeeper")]
[assembly: AssemblyProduct("GridKeeper")]
[assembly: AssemblyDescription("GridKeeper - Assetto Corsa server panel")]

public static class TaskbarIdentity
{
    const string AppId = "GridKeeper.Panel";

    [StructLayout(LayoutKind.Sequential, Pack = 4)]
    struct PropertyKey { public Guid Format; public int Id; }

    [StructLayout(LayoutKind.Sequential)]
    struct PropVariant { public ushort Type; public ushort R1, R2, R3; public IntPtr Value; public IntPtr Extra; }

    [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IPropertyStore
    {
        void GetCount(out uint count);
        void GetAt(uint index, out PropertyKey key);
        void GetValue(ref PropertyKey key, out PropVariant value);
        void SetValue(ref PropertyKey key, ref PropVariant value);
        void Commit();
    }

    [DllImport("shell32.dll")]
    static extern int SetCurrentProcessExplicitAppUserModelID([MarshalAs(UnmanagedType.LPWStr)] string id);
    [DllImport("shell32.dll")]
    static extern int SHGetPropertyStoreForWindow(IntPtr window, ref Guid iid, [MarshalAs(UnmanagedType.Interface)] out IPropertyStore store);

    // Call before the first window is shown.
    public static void SetProcess() { SetCurrentProcessExplicitAppUserModelID(AppId); }

    // Makes "Pin to taskbar" pin GridKeeper.exe with its logo.
    public static void SetWindow(IntPtr window, string exe)
    {
        Guid iid = new Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99");
        IPropertyStore store;
        if (SHGetPropertyStoreForWindow(window, ref iid, out store) != 0) return;
        Set(store, 2, "\"" + exe + "\"");      // relaunch command
        Set(store, 4, "GridKeeper");           // relaunch name
        Set(store, 3, exe + ",0");             // relaunch icon
        Set(store, 5, AppId);
        store.Commit();
        Marshal.ReleaseComObject(store);
    }

    static void Set(IPropertyStore store, int id, string text)
    {
        PropertyKey key = new PropertyKey();
        key.Format = new Guid("9F4C2855-9F79-4B39-A8D0-E1D42DE1D5F3");
        key.Id = id;
        PropVariant v = new PropVariant();
        v.Type = 31;                           // VT_LPWSTR
        v.Value = Marshal.StringToCoTaskMemUni(text);
        try { store.SetValue(ref key, ref v); }
        finally { Marshal.FreeCoTaskMem(v.Value); }
    }
}

class Splash : Form
{
    readonly Process panel;
    readonly EventWaitHandle ready;
    readonly DateTime started = DateTime.Now;
    readonly System.Windows.Forms.Timer timer = new System.Windows.Forms.Timer();
    readonly Image logo;
    readonly float k;                          // display scaling

    public Splash(string dir, Process panel, EventWaitHandle ready)
    {
        this.panel = panel;
        this.ready = ready;
        using (Graphics g = CreateGraphics()) k = g.DpiX / 96f;
        Text = "GridKeeper";
        AutoScaleMode = AutoScaleMode.None;
        FormBorderStyle = FormBorderStyle.None;
        StartPosition = FormStartPosition.CenterScreen;
        ClientSize = new Size((int)(440 * k), (int)(190 * k));
        BackColor = Color.FromArgb(17, 24, 39);
        DoubleBuffered = true;
        try { Icon = new Icon(Path.Combine(dir, @"branding\gridkeeper.ico")); } catch { }
        try { logo = Image.FromFile(Path.Combine(dir, @"branding\gridkeeper.png")); } catch { }
        using (GraphicsPath p = Rounded(new RectangleF(0, 0, ClientSize.Width, ClientSize.Height), 18 * k)) Region = new Region(p);
        timer.Interval = 30;
        timer.Tick += delegate { Tick(); };
        timer.Start();
    }

    void Tick()
    {
        // Close when the panel says its window is up, or when it stopped, or after two minutes.
        if (ready.WaitOne(0) || panel.HasExited || (DateTime.Now - started).TotalMinutes > 2) { timer.Stop(); Close(); return; }
        Invalidate();
    }

    static GraphicsPath Rounded(RectangleF r, float d)
    {
        GraphicsPath p = new GraphicsPath();
        p.AddArc(r.X, r.Y, d, d, 180, 90);
        p.AddArc(r.Right - d, r.Y, d, d, 270, 90);
        p.AddArc(r.Right - d, r.Bottom - d, d, d, 0, 90);
        p.AddArc(r.X, r.Bottom - d, d, d, 90, 90);
        p.CloseFigure();
        return p;
    }

    protected override void OnPaint(PaintEventArgs e)
    {
        Graphics g = e.Graphics;
        g.SmoothingMode = SmoothingMode.AntiAlias;
        g.InterpolationMode = InterpolationMode.HighQualityBicubic;
        g.TextRenderingHint = System.Drawing.Text.TextRenderingHint.ClearTypeGridFit;
        g.ScaleTransform(k, k);
        if (logo != null) g.DrawImage(logo, 26, 28, 104, 104);
        using (Font big = new Font("Segoe UI", 34, FontStyle.Bold, GraphicsUnit.Pixel))
        using (Font small = new Font("Segoe UI", 14, FontStyle.Regular, GraphicsUnit.Pixel))
        using (Brush dim = new SolidBrush(Color.FromArgb(156, 163, 175)))
        {
            g.DrawString("GridKeeper", big, Brushes.White, 148, 40);
            g.DrawString("Loading your cars and tracks...", small, dim, 152, 90);
        }
        // Moving bar: shows it is working without pretending to know how far along it is.
        float t = (float)((DateTime.Now - started).TotalMilliseconds % 1400 / 1400);
        using (Brush track = new SolidBrush(Color.FromArgb(31, 41, 55))) g.FillRectangle(track, 26, 156, 388, 4);
        using (Brush bar = new SolidBrush(Color.FromArgb(239, 68, 68)))
        {
            float x = -120 + t * 508;
            float from = Math.Max(0, x), to = Math.Min(388, x + 120);
            if (to > from) g.FillRectangle(bar, 26 + from, 156, to - from, 4);
        }
    }
}

static class Launcher
{
    [DllImport("user32.dll")] static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] static extern bool AllowSetForegroundWindow(int pid);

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
            SetProcessDPIAware();
            try { TaskbarIdentity.SetProcess(); } catch { }
            Application.EnableVisualStyles();
            string name = "GridKeeper-" + Guid.NewGuid().ToString("N");
            using (EventWaitHandle ready = new EventWaitHandle(false, EventResetMode.ManualReset, name))
            {
                string ps = Path.Combine(Environment.SystemDirectory, @"WindowsPowerShell\v1.0\powershell.exe");
                ProcessStartInfo si = new ProcessStartInfo(ps, "-NoProfile -ExecutionPolicy Bypass -STA -File \"" + panel + "\"");
                si.UseShellExecute = false;
                si.CreateNoWindow = true;
                si.WorkingDirectory = dir;
                si.EnvironmentVariables["GRIDKEEPER_READY"] = name;
                using (Process p = Process.Start(si))
                {
                    AllowSetForegroundWindow(p.Id);
                    Application.Run(new Splash(dir, p, ready));
                }
            }
            return 0;
        }
        catch (Exception e)
        {
            MessageBox.Show("GridKeeper could not start:\n\n" + e.Message, "GridKeeper");
            return 1;
        }
    }
}

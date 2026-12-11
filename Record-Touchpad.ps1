# Record-Touchpad.ps1
# Logs raw finger positions (in mm, straight from the precision touchpad) and the
# cursor position, so we can measure how Windows maps finger speed to cursor speed.
# No admin, no driver. It only reads; the one thing it does is move the cursor back
# to the screen centre each time you lift your finger (so fast strokes don't hit the edge).
#
# Usage:  .\Record-Touchpad.ps1                       # 40 s recording into .\recordings
#         .\Record-Touchpad.ps1 -Seconds 60 -OutDir C:\somewhere
#         .\Record-Touchpad.ps1 -CompileOnly          # just check that it builds

param(
    [int]$Seconds = 40,
    [string]$OutDir = (Join-Path $PSScriptRoot 'recordings'),
    [switch]$CompileOnly
)

$code = @'
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows.Forms;

public class TouchpadRecorder : Form
{
    [StructLayout(LayoutKind.Sequential)]
    struct RAWINPUTDEVICE { public ushort usUsagePage; public ushort usUsage; public uint dwFlags; public IntPtr hwndTarget; }
    [StructLayout(LayoutKind.Sequential)]
    struct RAWINPUTHEADER { public uint dwType; public uint dwSize; public IntPtr hDevice; public IntPtr wParam; }
    [StructLayout(LayoutKind.Sequential)]
    struct POINT { public int X; public int Y; }

    [StructLayout(LayoutKind.Sequential)]
    struct HIDP_CAPS
    {
        public ushort Usage, UsagePage, InputReportByteLength, OutputReportByteLength, FeatureReportByteLength;
        [MarshalAs(UnmanagedType.ByValArray, SizeConst = 17)] public ushort[] Reserved;
        public ushort NumberLinkCollectionNodes, NumberInputButtonCaps, NumberInputValueCaps, NumberInputDataIndices,
            NumberOutputButtonCaps, NumberOutputValueCaps, NumberOutputDataIndices,
            NumberFeatureButtonCaps, NumberFeatureValueCaps, NumberFeatureDataIndices;
    }

    [StructLayout(LayoutKind.Sequential)]
    struct HIDP_VALUE_CAPS
    {
        public ushort UsagePage; public byte ReportID; public byte IsAlias; public ushort BitField; public ushort LinkCollection;
        public ushort LinkUsage; public ushort LinkUsagePage; public byte IsRange; public byte IsStringRange; public byte IsDesignatorRange;
        public byte IsAbsolute; public byte HasNull; public byte Reserved; public ushort BitSize; public ushort ReportCount;
        public ushort R0, R1, R2, R3, R4;
        public uint UnitsExp; public uint Units; public int LogicalMin, LogicalMax, PhysicalMin, PhysicalMax;
        public ushort Usage, U1, U2, U3, U4, U5, U6, U7;   // NotRange.Usage == Range.UsageMin
    }

    [DllImport("user32.dll", SetLastError = true)] static extern bool RegisterRawInputDevices(RAWINPUTDEVICE[] p, uint n, uint cb);
    [DllImport("user32.dll")] static extern uint GetRawInputData(IntPtr h, uint cmd, IntPtr data, ref uint size, uint cbHeader);
    [DllImport("user32.dll")] static extern uint GetRawInputDeviceInfo(IntPtr h, uint cmd, IntPtr data, ref uint size);
    [DllImport("user32.dll")] static extern bool GetCursorPos(out POINT p);
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [DllImport("user32.dll")] static extern int GetSystemMetrics(int i);
    [DllImport("user32.dll")] static extern IntPtr SetProcessDpiAwarenessContext(IntPtr v);
    [DllImport("user32.dll")] static extern IntPtr MonitorFromPoint(POINT pt, uint flags);
    [DllImport("shcore.dll")] static extern int GetDpiForMonitor(IntPtr mon, int type, out uint dpiX, out uint dpiY);
    [DllImport("hid.dll")] static extern int HidP_GetCaps(IntPtr pp, out HIDP_CAPS caps);
    [DllImport("hid.dll")] static extern int HidP_GetValueCaps(int type, [Out] HIDP_VALUE_CAPS[] caps, ref ushort len, IntPtr pp);
    [DllImport("hid.dll")] static extern int HidP_GetUsageValue(int type, ushort page, ushort link, ushort usage, out uint value, IntPtr pp, byte[] report, uint len);
    [DllImport("hid.dll")] static extern int HidP_GetUsages(int type, ushort page, ushort link, [Out] ushort[] usages, ref uint len, IntPtr pp, byte[] report, uint len2);

    const int WM_INPUT = 0x00FF;
    const uint RID_INPUT = 0x10000003, RIDI_PREPARSEDDATA = 0x20000005, RIDEV_INPUTSINK = 0x100;
    const int HIDP_OK = 0x00110000, HidP_Input = 0;

    class Slot { public ushort Link; public double MmX, MmY; }
    class Dev { public int Index; public IntPtr Pp; public List<Slot> Slots = new List<Slot>(); }

    readonly Dictionary<IntPtr, Dev> devices = new Dictionary<IntPtr, Dev>();
    readonly StreamWriter writer;
    readonly Stopwatch sw = Stopwatch.StartNew();
    readonly Label label;
    readonly Timer timer;
    readonly CultureInfo inv = CultureInfo.InvariantCulture;
    int secondsLeft;
    bool wasTouching;
    public int Rows;
    public static bool DpiAware;
    public static int ScreenW, ScreenH;
    public static double RawDpiX;   // physical pixels per inch of the main screen (0 if unknown)
    public static int TouchpadSlots;
    public static string TouchpadInfo = "";

    public TouchpadRecorder(string path, int seconds)
    {
        writer = new StreamWriter(path, false, new UTF8Encoding(false));
        writer.WriteLine("t_ms,device,contact_count,slot,contact_id,x_raw,y_raw,x_mm,y_mm,cur_x,cur_y");
        secondsLeft = seconds;
        Text = "Touchpad recorder";
        TopMost = true;
        FormBorderStyle = FormBorderStyle.FixedToolWindow;
        StartPosition = FormStartPosition.Manual;
        Location = new Point(40, 40);
        ClientSize = new Size(620, 120);
        label = new Label();
        label.Dock = DockStyle.Fill;
        label.Font = new Font("Segoe UI", 11);
        label.TextAlign = ContentAlignment.MiddleCenter;
        Controls.Add(label);
        UpdateLabel();
        timer = new Timer();
        timer.Interval = 1000;
        timer.Tick += delegate { secondsLeft--; UpdateLabel(); if (secondsLeft <= 0) Close(); };
        timer.Start();
    }

    void UpdateLabel()
    {
        label.Text = "Recording: " + secondsLeft + " s left   (rows: " + Rows + ")\n" +
                     "One finger only. Short strokes in all directions,\nfrom very slow crawls to fast flicks. Lift between strokes.";
    }

    protected override void OnHandleCreated(EventArgs e)
    {
        base.OnHandleCreated(e);
        var rid = new RAWINPUTDEVICE[1];
        rid[0].usUsagePage = 0x0D; rid[0].usUsage = 0x05; rid[0].dwFlags = RIDEV_INPUTSINK; rid[0].hwndTarget = Handle;
        if (!RegisterRawInputDevices(rid, 1, (uint)Marshal.SizeOf(typeof(RAWINPUTDEVICE))))
            throw new Exception("RegisterRawInputDevices failed: " + Marshal.GetLastWin32Error());
    }

    protected override void OnFormClosed(FormClosedEventArgs e)
    {
        timer.Stop();
        writer.Flush();
        writer.Close();
        foreach (var d in devices.Values) if (d.Pp != IntPtr.Zero) Marshal.FreeHGlobal(d.Pp);
        base.OnFormClosed(e);
    }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == WM_INPUT)
        {
            try { HandleInput(m.LParam); }
            catch (Exception ex) { writer.WriteLine("#error," + ex.Message.Replace(',', ';')); }
        }
        base.WndProc(ref m);
    }

    void HandleInput(IntPtr hRaw)
    {
        double t = sw.Elapsed.TotalMilliseconds;
        POINT cur; GetCursorPos(out cur);
        int hdr = Marshal.SizeOf(typeof(RAWINPUTHEADER));
        uint size = 0;
        GetRawInputData(hRaw, RID_INPUT, IntPtr.Zero, ref size, (uint)hdr);
        if (size == 0) return;
        IntPtr buf = Marshal.AllocHGlobal((int)size);
        try
        {
            if (GetRawInputData(hRaw, RID_INPUT, buf, ref size, (uint)hdr) != size) return;
            var h = (RAWINPUTHEADER)Marshal.PtrToStructure(buf, typeof(RAWINPUTHEADER));
            if (h.dwType != 2) return;   // RIM_TYPEHID
            Dev dev = GetDev(h.hDevice);
            if (dev.Slots.Count == 0) return;
            int sizeHid = Marshal.ReadInt32(buf, hdr);
            int count = Marshal.ReadInt32(buf, hdr + 4);
            for (int r = 0; r < count; r++)
            {
                byte[] rep = new byte[sizeHid];
                Marshal.Copy(IntPtr.Add(buf, hdr + 8 + r * sizeHid), rep, 0, sizeHid);
                uint cc;
                long contactCount = HidP_GetUsageValue(HidP_Input, 0x0D, 0, 0x54, out cc, dev.Pp, rep, (uint)sizeHid) == HIDP_OK ? (long)cc : -1L;
                bool any = false;
                for (int s = 0; s < dev.Slots.Count; s++)
                {
                    Slot sl = dev.Slots[s];
                    if (!TipOn(dev, sl.Link, rep)) continue;
                    uint x, y, id;
                    if (HidP_GetUsageValue(HidP_Input, 0x01, sl.Link, 0x30, out x, dev.Pp, rep, (uint)sizeHid) != HIDP_OK) continue;
                    if (HidP_GetUsageValue(HidP_Input, 0x01, sl.Link, 0x31, out y, dev.Pp, rep, (uint)sizeHid) != HIDP_OK) continue;
                    long cid = HidP_GetUsageValue(HidP_Input, 0x0D, sl.Link, 0x51, out id, dev.Pp, rep, (uint)sizeHid) == HIDP_OK ? (long)id : -1L;
                    any = true;
                    writer.WriteLine(string.Format(inv, "{0:F3},{1},{2},{3},{4},{5},{6},{7:F4},{8:F4},{9},{10}",
                        t, dev.Index, contactCount, s, cid, x, y, x * sl.MmX, y * sl.MmY, cur.X, cur.Y));
                    Rows++;
                }
                if (!any && wasTouching)
                {
                    writer.WriteLine(string.Format(inv, "#lift,{0:F3}", t));
                    SetCursorPos(ScreenW / 2, ScreenH / 2);
                }
                wasTouching = any;
            }
        }
        finally { Marshal.FreeHGlobal(buf); }
    }

    bool TipOn(Dev dev, ushort link, byte[] rep)
    {
        uint n = 64;
        var usages = new ushort[64];
        if (HidP_GetUsages(HidP_Input, 0x0D, link, usages, ref n, dev.Pp, rep, (uint)rep.Length) != HIDP_OK) return false;
        for (int i = 0; i < n; i++) if (usages[i] == 0x42) return true;
        return false;
    }

    Dev GetDev(IntPtr h)
    {
        Dev d;
        if (devices.TryGetValue(h, out d)) return d;
        d = new Dev();
        d.Index = devices.Count;
        devices[h] = d;
        uint size = 0;
        GetRawInputDeviceInfo(h, RIDI_PREPARSEDDATA, IntPtr.Zero, ref size);
        if (size == 0) return d;
        d.Pp = Marshal.AllocHGlobal((int)size);
        if (GetRawInputDeviceInfo(h, RIDI_PREPARSEDDATA, d.Pp, ref size) == unchecked((uint)-1)) return d;
        HIDP_CAPS caps;
        if (HidP_GetCaps(d.Pp, out caps) != HIDP_OK) return d;
        ushort n = caps.NumberInputValueCaps;
        var vc = new HIDP_VALUE_CAPS[n];
        if (HidP_GetValueCaps(HidP_Input, vc, ref n, d.Pp) != HIDP_OK) return d;
        var xs = new Dictionary<ushort, HIDP_VALUE_CAPS>();
        var ys = new Dictionary<ushort, HIDP_VALUE_CAPS>();
        for (int i = 0; i < n; i++)
        {
            if (vc[i].UsagePage != 1 || vc[i].IsRange != 0) continue;
            if (vc[i].Usage == 0x30) xs[vc[i].LinkCollection] = vc[i];
            if (vc[i].Usage == 0x31) ys[vc[i].LinkCollection] = vc[i];
        }
        foreach (var kv in xs)
        {
            if (!ys.ContainsKey(kv.Key)) continue;
            var s = new Slot();
            s.Link = kv.Key; s.MmX = MmPerUnit(kv.Value); s.MmY = MmPerUnit(ys[kv.Key]);
            d.Slots.Add(s);
            TouchpadSlots++;
            var c = kv.Value;
            TouchpadInfo = string.Format(inv, "{0:F1} x {1:F1} mm", (c.LogicalMax - c.LogicalMin) * s.MmX, (ys[kv.Key].LogicalMax - ys[kv.Key].LogicalMin) * s.MmY);
            writer.WriteLine(string.Format(inv, "#slot,device={0},link={1},xlog={2}..{3},xphys={4}..{5},units=0x{6:X},exp=0x{7:X},mm_per_x={8},mm_per_y={9}",
                d.Index, kv.Key, c.LogicalMin, c.LogicalMax, c.PhysicalMin, c.PhysicalMax, c.Units, c.UnitsExp, s.MmX, s.MmY));
        }
        d.Slots.Sort((a, b) => a.Link.CompareTo(b.Link));
        return d;
    }

    static double MmPerUnit(HIDP_VALUE_CAPS c)
    {
        double phys = (double)c.PhysicalMax - c.PhysicalMin, log = (double)c.LogicalMax - c.LogicalMin;
        if (phys <= 0 || log <= 0) return double.NaN;
        int e = (int)(c.UnitsExp & 0xF); if (e > 7) e -= 16;
        uint u = c.Units & 0xFF;
        double unit = u == 0x11 ? 10.0 : (u == 0x13 ? 25.4 : double.NaN);   // cm or inch
        return phys * Math.Pow(10, e) * unit / log;
    }

    public static int Run(string path, int seconds)
    {
        DpiAware = SetProcessDpiAwarenessContext(new IntPtr(-4)) != IntPtr.Zero;   // per-monitor v2 -> physical pixels
        ScreenW = GetSystemMetrics(0); ScreenH = GetSystemMetrics(1);
        uint dx, dy;
        POINT origin; origin.X = 0; origin.Y = 0;
        IntPtr mon = MonitorFromPoint(origin, 1);                       // primary monitor
        if (GetDpiForMonitor(mon, 2, out dx, out dy) == 0 && dx >= 100 && dx <= 800) RawDpiX = dx;   // MDT_RAW_DPI
        Application.EnableVisualStyles();
        var f = new TouchpadRecorder(path, seconds);
        Application.Run(f);
        return f.Rows;
    }
}
'@

Add-Type -TypeDefinition $code -ReferencedAssemblies System.Windows.Forms, System.Drawing -ErrorAction Stop
if ($CompileOnly) { Write-Host 'Compiled OK.'; return }

New-Item -ItemType Directory -Force $OutDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
$csv   = Join-Path $OutDir "touchpad-log-$stamp.csv"
$meta  = Join-Path $OutDir "touchpad-log-$stamp.json"

Write-Host "Recording for $Seconds seconds. Follow the instructions in the small window."
$rows = [TouchpadRecorder]::Run($csv, $Seconds)

$rawDpi = [TouchpadRecorder]::RawDpiX
$screenMm = if ($rawDpi -gt 0) { [math]::Round([TouchpadRecorder]::ScreenW / $rawDpi * 25.4, 1) } else { $null }
if ([TouchpadRecorder]::TouchpadSlots -eq 0) {
    Remove-Item $csv -ErrorAction SilentlyContinue
    Write-Warning ('No touchpad movement was received (screen: {0} mm wide). Use the touchpad during the recording. ' -f $screenMm +
        'This tool also needs a Windows "precision touchpad": Settings > Bluetooth & devices > Touchpad should say "Your PC has a precision touchpad".')
    exit 1
}

$m = Get-ItemProperty 'HKCU:\Control Panel\Mouse'
$t = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\PrecisionTouchPad'
$hex = { param($b) ($b | ForEach-Object { '{0:X2}' -f $_ }) -join ' ' }
$refresh = $null
try { $refresh = (Get-CimInstance Win32_VideoController -ErrorAction Stop | Select-Object -First 1).CurrentRefreshRate } catch {}
[ordered]@{
    recorded               = (Get-Date).ToString('s')
    seconds                = $Seconds
    rows                   = $rows
    dpi_aware              = [TouchpadRecorder]::DpiAware
    screen_w_px            = [TouchpadRecorder]::ScreenW
    screen_h_px            = [TouchpadRecorder]::ScreenH
    screen_raw_dpi         = $rawDpi
    screen_width_mm        = $screenMm
    touchpad_size          = [TouchpadRecorder]::TouchpadInfo
    refresh_hz             = $refresh
    CursorSpeed            = $t.CursorSpeed
    HonorMouseAccelSetting = $t.HonorMouseAccelSetting
    MouseSpeed             = $m.MouseSpeed
    MouseSensitivity       = $m.MouseSensitivity
    SmoothMouseXCurve      = & $hex $m.SmoothMouseXCurve
    SmoothMouseYCurve      = & $hex $m.SmoothMouseYCurve
} | ConvertTo-Json | Out-File $meta -Encoding utf8

Write-Host "Done: $rows touchpad reports recorded."
Write-Host "Touchpad: $([TouchpadRecorder]::TouchpadInfo); screen: $(if ($screenMm) { "$screenMm mm wide" } else { 'width unknown (give --screen-width-mm when fitting)' })"
Write-Host "Data:     $csv"
Write-Host "Settings: $meta"
if ($rows -lt 1500) { Write-Warning 'That is not much movement. Keep your finger moving for most of the recording.' }

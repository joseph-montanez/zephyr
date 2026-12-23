# Create a layout, capture the bottom tab strip at 2x.
Add-Type -ReferencedAssemblies @("System.Drawing", "System.Windows.Forms") @"
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
public static class Flow {
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern void mouse_event(uint f, uint dx, uint dy, uint d, UIntPtr e);
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    public static void Click(IntPtr hWnd, int x, int y) {
        RECT r; GetWindowRect(hWnd, out r);
        SetCursorPos(r.Left + x, r.Top + y);
        mouse_event(0x0002, 0, 0, 0, UIntPtr.Zero);
        mouse_event(0x0004, 0, 0, 0, UIntPtr.Zero);
    }
    public static void Cap(IntPtr hWnd, string path, int top, int height, int scale) {
        RECT r; GetWindowRect(hWnd, out r);
        int w = r.Right - r.Left;
        var full = new Bitmap(w, r.Bottom - r.Top, PixelFormat.Format32bppArgb);
        using (var g = Graphics.FromImage(full)) { g.CopyFromScreen(r.Left, r.Top, 0, 0, new Size(w, r.Bottom - r.Top)); }
        var crop = new Bitmap(w, height, PixelFormat.Format32bppArgb);
        using (var g = Graphics.FromImage(crop)) { g.DrawImage(full, new Rectangle(0, 0, w, height), new Rectangle(0, top, w, height), GraphicsUnit.Pixel); }
        var big = new Bitmap(w * scale, height * scale, PixelFormat.Format32bppArgb);
        using (var g = Graphics.FromImage(big)) {
            g.InterpolationMode = System.Drawing.Drawing2D.InterpolationMode.NearestNeighbor;
            g.DrawImage(crop, new Rectangle(0, 0, w * scale, height * scale));
        }
        big.Save(path, ImageFormat.Png);
    }
}
"@

$proc = Get-Process Zephyr -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $proc) { Write-Host "Zephyr not running"; exit 1 }
[Flow]::SetForegroundWindow($proc.MainWindowHandle) | Out-Null
Start-Sleep -Milliseconds 300
[Flow]::Click($proc.MainWindowHandle, 400, 350)
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait("LAYOUT{ENTER}")
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait("N{ENTER}")
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait("TestThree{ENTER}")
Start-Sleep -Seconds 2
[Flow]::Cap($proc.MainWindowHandle, "$env:TEMP\zephyr_fit.png", 1090, 126, 2)
Write-Host "saved $env:TEMP\zephyr_fit.png"

Add-Type -ReferencedAssemblies @("System.Drawing") @"
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
public static class ShotC2 {
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    public static void Cap(IntPtr hWnd, string path) {
        RECT r; GetWindowRect(hWnd, out r);
        int w = r.Right - r.Left, h = r.Bottom - r.Top;
        var bmp = new Bitmap(w, h, PixelFormat.Format32bppArgb);
        using (var g = Graphics.FromImage(bmp)) { g.CopyFromScreen(r.Left, r.Top, 0, 0, new Size(w, h)); }
        bmp.Save(path, ImageFormat.Png);
    }
}
"@
$proc = Get-Process Zephyr -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $proc) { Write-Host "Zephyr not running"; exit 1 }
[ShotC2]::SetForegroundWindow($proc.MainWindowHandle) | Out-Null
Start-Sleep -Milliseconds 300
[ShotC2]::Cap($proc.MainWindowHandle, "$env:TEMP\zephyr_dbg.png")
Write-Host "saved"

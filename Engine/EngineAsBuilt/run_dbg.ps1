# Create a layout so the bar renders, then wait for debug file lines.
Add-Type -ReferencedAssemblies @("System.Drawing", "System.Windows.Forms") @"
using System;
using System.Runtime.InteropServices;
public static class Kbd {
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern void mouse_event(uint f, uint dx, uint dy, uint d, UIntPtr e);
    [DllImport("user32.dll")] static extern bool SetCursorPos(int x, int y);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);
    public static void Click(IntPtr hWnd, int x, int y) {
        RECT r; GetWindowRect(hWnd, out r);
        SetCursorPos(r.Left + x, r.Top + y);
        mouse_event(0x0002, 0, 0, 0, UIntPtr.Zero);
        mouse_event(0x0004, 0, 0, 0, UIntPtr.Zero);
    }
}
"@

$proc = Get-Process Zephyr -ErrorAction SilentlyContinue | Select-Object -First 1
if (-not $proc) { Write-Host "Zephyr not running"; exit 1 }
[Kbd]::SetForegroundWindow($proc.MainWindowHandle) | Out-Null
Start-Sleep -Milliseconds 300
[Kbd]::Click($proc.MainWindowHandle, 400, 350)
Start-Sleep -Milliseconds 300
[System.Windows.Forms.SendKeys]::SendWait("LAYOUT{ENTER}")
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait("N{ENTER}")
Start-Sleep -Milliseconds 500
[System.Windows.Forms.SendKeys]::SendWait("DbgCheck{ENTER}")
Start-Sleep -Seconds 8
Get-Content "$env:TEMP\tabbar_dbg.txt" -ErrorAction SilentlyContinue | Select-Object -Last 10

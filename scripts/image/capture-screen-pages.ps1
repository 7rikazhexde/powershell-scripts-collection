#requires -Version 5.1
<#
.SYNOPSIS
    全画面キャプチャの保存と、左矢印キーによるページ送りを指定回数だけ繰り返します。

.DESCRIPTION
    1. 保存先フォルダーをダイアログで選択します。
    2. キャプチャ回数を入力します。
    3. キャプチャしたいウィンドウを前面に出し、そのまま Space キーを押すと始まります。
    4. 「全画面キャプチャを PNG で保存 → 左矢印キーを送信 → 待機」を指定回数繰り返します。
    5. 終了すると、保存先フォルダーをエクスプローラーで開きます。

    Ctrl+C で停止します。Space と Ctrl+C はホットキーとして登録するため、
    ターミナルに戻らなくても、どのウィンドウが前面にあっても効きます。
    その代わり、開始待ちの間の Space と、終了するまでの Ctrl+C（コピー）は、
    ほかのアプリでは使えません。

    Space を押したときに前面にあったウィンドウを対象とし、そのウィンドウがある
    モニター全体をキャプチャします。途中で別のウィンドウが前面になった場合は、
    無関係なアプリへのキー送信を防ぐため、対象が前面に戻るまで一時停止します。

.PARAMETER OutputDirectory
    保存先フォルダー。省略時はダイアログで選択します。

.PARAMETER Count
    キャプチャ回数。省略時は入力を求めます。

.PARAMETER IntervalMs
    左矢印キーの送信後、次のキャプチャまで待つ時間（ミリ秒）。既定値は 1000。
    ページの表示が間に合わない場合は大きくしてください。

.PARAMETER NoOpenFolder
    終了後に保存先フォルダーを開かないようにします。

.NOTES
    ファイル名: capture-screen-pages.ps1
    作成者: 7rikazhexde
    作成日: 2026-12-18
    バージョン: 0.1.0
    - Windows PowerShell 5.1 と PowerShell 7 (pwsh) の両方で動作します。
    - ファイル名は「<開始日時>_<連番>.png」です（例: 20261218-101500_0001.png）。
    - 管理者として実行中のアプリを対象にする場合は、このスクリプトも管理者として
      実行してください（Windows の制限により、通常権限からはキーを送信できません）。
    - UTF-8 (BOM 付き) で保存してください（日本語メッセージを含むため）。

.EXAMPLE
    .\capture-screen-pages.ps1
    保存先と回数を対話的に指定して実行します。

.EXAMPLE
    .\capture-screen-pages.ps1 -IntervalMs 2000
    ページ送り後の待機を 2 秒にして実行します。

.EXAMPLE
    .\capture-screen-pages.ps1 -OutputDirectory D:\captures -Count 20
    保存先と回数を引数で指定して実行します。
#>
[CmdletBinding()]
param(
    [string]$OutputDirectory,
    [ValidateRange(1, 9999)]
    [int]$Count,
    [ValidateRange(100, 60000)]
    [int]$IntervalMs = 1000,
    [switch]$NoOpenFolder
)

if ($PSBoundParameters['Debug']) { $DebugPreference = 'Continue' }

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

if (-not ('PageCapture.Native' -as [type])) {
    Add-Type -Namespace PageCapture -Name Native -MemberDefinition @'
[StructLayout(LayoutKind.Sequential)]
public struct RECT { public int Left, Top, Right, Bottom; }

[StructLayout(LayoutKind.Sequential)]
public struct MONITORINFO { public int cbSize; public RECT rcMonitor; public RECT rcWork; public uint dwFlags; }

[DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
[DllImport("user32.dll")] public static extern short GetAsyncKeyState(int vKey);
[DllImport("user32.dll")] public static extern bool IsWindow(IntPtr hWnd);
[DllImport("user32.dll")] public static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr dwExtraInfo);
[DllImport("user32.dll")] public static extern IntPtr SetThreadDpiAwarenessContext(IntPtr dpiContext);
[DllImport("user32.dll")] static extern IntPtr MonitorFromWindow(IntPtr hWnd, uint dwFlags);
[DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool GetMonitorInfo(IntPtr hMonitor, ref MONITORINFO lpmi);

public static RECT GetMonitorRect(IntPtr hWnd)
{
    MONITORINFO info = new MONITORINFO();
    info.cbSize = Marshal.SizeOf(typeof(MONITORINFO));
    if (!GetMonitorInfo(MonitorFromWindow(hWnd, 2), ref info))
        throw new InvalidOperationException("GetMonitorInfo failed.");
    return info.rcMonitor;
}
'@
}

if (-not ('PageCapture.Hotkeys' -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Threading;

namespace PageCapture
{
    // Hotkeys are delivered to the registering thread, so a dedicated thread
    // owns them and the script only reads the flags.
    public sealed class Hotkeys : IDisposable
    {
        [StructLayout(LayoutKind.Sequential)]
        struct MSG { public IntPtr hwnd; public uint message; public IntPtr wParam; public IntPtr lParam; public uint time; public int x; public int y; }

        [DllImport("user32.dll")] static extern bool RegisterHotKey(IntPtr hWnd, int id, uint modifiers, uint vk);
        [DllImport("user32.dll")] static extern bool UnregisterHotKey(IntPtr hWnd, int id);
        [DllImport("user32.dll")] static extern int GetMessage(out MSG msg, IntPtr hWnd, uint min, uint max);
        [DllImport("user32.dll")] static extern bool PostThreadMessage(uint threadId, uint msg, IntPtr wParam, IntPtr lParam);
        [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();

        const uint WM_QUIT = 0x12, WM_HOTKEY = 0x312, WM_RELEASE_SPACE = 0x8001;
        const uint MOD_CONTROL = 0x2, MOD_NOREPEAT = 0x4000;

        readonly Thread thread;
        readonly ManualResetEvent ready = new ManualResetEvent(false);
        uint threadId;
        volatile bool space;
        volatile bool stop;

        public bool SpaceRegistered { get; private set; }
        public bool StopRegistered { get; private set; }
        public bool StopPressed { get { return stop; } }

        public Hotkeys()
        {
            thread = new Thread(Run);
            thread.IsBackground = true;
            thread.Start();
            ready.WaitOne();
        }

        public bool TakeSpace()
        {
            bool pressed = space;
            if (pressed) space = false;
            return pressed;
        }

        public void ReleaseSpace() { PostThreadMessage(threadId, WM_RELEASE_SPACE, IntPtr.Zero, IntPtr.Zero); }

        public void Dispose()
        {
            PostThreadMessage(threadId, WM_QUIT, IntPtr.Zero, IntPtr.Zero);
            thread.Join(2000);
        }

        void Run()
        {
            threadId = GetCurrentThreadId();
            SpaceRegistered = RegisterHotKey(IntPtr.Zero, 1, MOD_NOREPEAT, 0x20);
            StopRegistered = RegisterHotKey(IntPtr.Zero, 2, MOD_CONTROL | MOD_NOREPEAT, 0x43);
            ready.Set();
            MSG msg;
            while (GetMessage(out msg, IntPtr.Zero, 0, 0) > 0)
            {
                if (msg.message == WM_RELEASE_SPACE) UnregisterHotKey(IntPtr.Zero, 1);
                else if (msg.message == WM_HOTKEY && msg.wParam.ToInt64() == 1) space = true;
                else if (msg.message == WM_HOTKEY && msg.wParam.ToInt64() == 2) stop = true;
            }
            UnregisterHotKey(IntPtr.Zero, 1);
            UnregisterHotKey(IntPtr.Zero, 2);
        }
    }
}
"@
}

function Select-OutputDirectory {
    # A topmost owner keeps the dialog from opening behind the console.
    $owner = New-Object System.Windows.Forms.Form -Property @{ TopMost = $true }
    $dialog = New-Object System.Windows.Forms.FolderBrowserDialog
    $dialog.Description = 'キャプチャの保存先を選択してください'
    $dialog.ShowNewFolderButton = $true
    try {
        if ($dialog.ShowDialog($owner) -eq [System.Windows.Forms.DialogResult]::OK) {
            return $dialog.SelectedPath
        }
    } finally {
        $dialog.Dispose()
        $owner.Dispose()
    }
}

function Read-CaptureCount {
    while ($true) {
        $value = 0
        $text = Read-Host 'キャプチャする回数を入力してください (1-9999)'
        if ([int]::TryParse($text, [ref]$value) -and $value -ge 1 -and $value -le 9999) { return $value }
        Write-Host '1 から 9999 までの整数を入力してください。' -ForegroundColor Yellow
    }
}

function Test-StopRequested {
    if ($script:hotkeys -and $script:hotkeys.StopPressed) { return $true }
    if ($script:hotkeys -and $script:hotkeys.StopRegistered) { return $false }
    # Another app already owns Ctrl+C as a hotkey: fall back to the key state.
    $ctrl = [PageCapture.Native]::GetAsyncKeyState(0x11)
    $c = [PageCapture.Native]::GetAsyncKeyState(0x43)
    # 0x8000: held down now. 0x0001: pressed since the last poll, which catches
    # a quick tap made while an image was being saved.
    return (($ctrl -band 0x8001) -ne 0) -and (($c -band 0x8001) -ne 0)
}

# Returns $false when a stop was requested during the wait.
function Wait-Interruptible {
    param([int]$Milliseconds)
    $timer = [System.Diagnostics.Stopwatch]::StartNew()
    do {
        if (Test-StopRequested) { return $false }
        Start-Sleep -Milliseconds 30
    } while ($timer.ElapsedMilliseconds -lt $Milliseconds)
    return (-not (Test-StopRequested))
}

function Save-MonitorCapture {
    param([IntPtr]$Window, [string]$Path)
    $rect = [PageCapture.Native]::GetMonitorRect($Window)
    $bitmap = New-Object System.Drawing.Bitmap (($rect.Right - $rect.Left), ($rect.Bottom - $rect.Top))
    try {
        $graphics = [System.Drawing.Graphics]::FromImage($bitmap)
        try {
            $graphics.CopyFromScreen($rect.Left, $rect.Top, 0, 0, $bitmap.Size)
        } finally {
            $graphics.Dispose()
        }
        $bitmap.Save($Path, [System.Drawing.Imaging.ImageFormat]::Png)
    } finally {
        $bitmap.Dispose()
    }
}

function Send-LeftArrow {
    # VK_LEFT is an extended key; without the flag it is the numpad variant.
    [PageCapture.Native]::keybd_event(0x25, 0x4B, 0x1, [UIntPtr]::Zero)
    [PageCapture.Native]::keybd_event(0x25, 0x4B, 0x3, [UIntPtr]::Zero)
}

# Returns $false when stopped, or when the target window was closed.
function Wait-TargetForeground {
    param([IntPtr]$Window)
    $notified = $false
    while ([PageCapture.Native]::GetForegroundWindow() -ne $Window) {
        if (-not [PageCapture.Native]::IsWindow($Window)) {
            Write-Host '対象のウィンドウが閉じられました。' -ForegroundColor Yellow
            return $false
        }
        if (-not $notified) {
            Write-Host '一時停止中: 対象のウィンドウを前面に戻すと再開します。' -ForegroundColor Yellow
            $notified = $true
        }
        if (-not (Wait-Interruptible 100)) { return $false }
    }
    # Give the window time to repaint after it comes back to the front.
    if ($notified) { return (Wait-Interruptible 500) }
    return $true
}

# Returns the number of images saved.
function Invoke-PageCapture {
    param([IntPtr]$Window, [string]$Directory, [int]$Count, [int]$IntervalMs)

    # Per-monitor DPI awareness: otherwise scaled displays report virtualized
    # sizes and the capture is cropped.
    [void][PageCapture.Native]::SetThreadDpiAwarenessContext([IntPtr](-4))

    $prefix = Get-Date -Format 'yyyyMMdd-HHmmss'
    $saved = 0
    for ($i = 1; $i -le $Count; $i++) {
        if (Test-StopRequested) { break }
        if (-not (Wait-TargetForeground $Window)) { break }

        $path = Join-Path $Directory ('{0}_{1:D4}.png' -f $prefix, $i)
        Save-MonitorCapture -Window $Window -Path $path
        $saved++
        Write-Host "[$i/$Count] $path"

        if (Test-StopRequested) { break }
        # Focus may have moved while the image was being saved.
        if (-not (Wait-TargetForeground $Window)) { break }
        Send-LeftArrow
        if ($i -lt $Count -and -not (Wait-Interruptible $IntervalMs)) { break }
    }
    return $saved
}

function Invoke-Main {
    if (-not $OutputDirectory) { $script:OutputDirectory = Select-OutputDirectory }
    if (-not $OutputDirectory) {
        Write-Host '保存先が選択されなかったため終了します。' -ForegroundColor Yellow
        return 0
    }
    $directory = (New-Item -ItemType Directory -Path $OutputDirectory -Force -ErrorAction Stop).FullName
    $total = $Count
    if (-not $total) {
        $total = Read-CaptureCount
        # The count was just typed here, so this is certainly the terminal.
        $script:consoleWindow = [PageCapture.Native]::GetForegroundWindow()
    }

    Write-Host ''
    Write-Host "保存先: $directory" -ForegroundColor Cyan
    Write-Host "回数  : $total 回" -ForegroundColor Cyan
    Write-Host ''
    Write-Host 'キャプチャするウィンドウを前面に出して、そのまま Space キーを押してください。' -ForegroundColor Green
    Write-Host 'Ctrl+C で停止します（どのウィンドウが前面にあっても有効です）。'

    $oldTreatControlC = [Console]::TreatControlCAsInput
    # Keeps the fallback polling in charge of Ctrl+C, so the summary is always shown.
    [Console]::TreatControlCAsInput = $true
    $script:hotkeys = New-Object PageCapture.Hotkeys
    try {
        # Discard key presses recorded before this point.
        [void](Test-StopRequested)
        [void][PageCapture.Native]::GetAsyncKeyState(0x20)

        $target = [IntPtr]::Zero
        while ($target -eq [IntPtr]::Zero) {
            if (-not (Wait-Interruptible 30)) {
                Write-Host '停止しました。' -ForegroundColor Yellow
                return 0
            }
            $pressed = if ($script:hotkeys.SpaceRegistered) { $script:hotkeys.TakeSpace() }
                       else { ([PageCapture.Native]::GetAsyncKeyState(0x20) -band 0x8001) -ne 0 }
            if (-not $pressed) { continue }
            $window = [PageCapture.Native]::GetForegroundWindow()
            if ($window -eq $script:consoleWindow) {
                Write-Host 'ターミナルが前面にあります。キャプチャするウィンドウを前面に出してから Space キーを押してください。' -ForegroundColor Yellow
            } else {
                $target = $window
            }
        }
        $script:hotkeys.ReleaseSpace()
        Write-Host '開始しました。'
        $saved = Invoke-PageCapture -Window $target -Directory $directory -Count $total -IntervalMs $IntervalMs

        Write-Host ''
        if ($saved -eq $total) {
            Write-Host "完了しました: $saved 枚を保存しました。" -ForegroundColor Green
        } else {
            Write-Host "停止しました: $saved / $total 枚を保存しました。" -ForegroundColor Yellow
        }
        Write-Host "保存先: $directory" -ForegroundColor Cyan
        if ($saved -gt 0 -and -not $NoOpenFolder) { Invoke-Item -LiteralPath $directory }
        return 0
    } finally {
        $script:hotkeys.Dispose()
        $script:hotkeys = $null
        # Drop the buffered Ctrl+C so it does not leak into the next prompt.
        while ([Console]::KeyAvailable) { [void][Console]::ReadKey($true) }
        [Console]::TreatControlCAsInput = $oldTreatControlC
    }
}

$exitCode = 1
# Remembered before any dialog opens, while the terminal still has the focus.
$consoleWindow = [PageCapture.Native]::GetForegroundWindow()
try {
    $exitCode = Invoke-Main
} catch {
    Write-Host "エラー: $($_.Exception.Message)" -ForegroundColor Red
}

# Started from Explorer's context menu, the window closes as soon as the script
# ends, so keep it open long enough to read the result.
$parentId = (Get-CimInstance Win32_Process -Filter "ProcessId=$PID" -ErrorAction SilentlyContinue).ParentProcessId
$parentName = if ($parentId) { (Get-Process -Id $parentId -ErrorAction SilentlyContinue).ProcessName }
if ($parentName -eq 'explorer') {
    Read-Host 'Enter キーを押すと終了します' | Out-Null
}
exit $exitCode

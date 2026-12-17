#requires -Version 5.1
<#
.SYNOPSIS
    winget のアップグレードを複数パッケージ同時に（並列で）実行します。

.DESCRIPTION
    `winget upgrade --all --include-unknown` は 1 パッケージずつ順番に処理するため時間がかかります。
    このスクリプトは `winget upgrade --include-unknown` の一覧を取得し、パッケージごとに
    `winget upgrade --id <Id> --exact` を ForEach-Object -Parallel で同時実行します。

    - 各パッケージの winget 出力は個別のログファイルへ保存し、画面には開始／完了と最後に結果一覧を表示します。
    - Windows Installer（MSI）は同時に 1 つしかインストールできないため、
      「別のインストールが進行中（1618）」で失敗したものは待機してから自動で再試行します。
    - winget 自身（Microsoft.AppInstaller）と PowerShell（Microsoft.PowerShell）は、
      並列処理中に更新すると実行中のプロセスに影響するため、並列処理の後に 1 件ずつ実行します。

.PARAMETER ThrottleLimit
    同時に実行するアップグレードの最大数。既定値は 4。

.PARAMETER ExcludeId
    アップグレード対象から除外するパッケージ ID（完全一致、複数指定可）。

.PARAMETER SerialId
    並列ではなく最後に 1 件ずつ実行するパッケージ ID。
    既定値は Microsoft.AppInstaller と Microsoft.PowerShell。

.PARAMETER SkipUnknown
    インストール済みバージョンが不明なパッケージ（--include-unknown で出てくるもの）を対象外にします。

.PARAMETER ListOnly
    アップグレード対象の一覧を表示するだけで、実際のアップグレードは行いません。

.PARAMETER MaxRetry
    1618（別のインストールが進行中）で失敗したときの再試行回数。既定値は 3。

.PARAMETER RetryDelaySec
    再試行までの待機秒数。既定値は 30。

.PARAMETER LogDirectory
    ログの保存先。既定値は %TEMP%\winget-upgrade-parallel\<日時>。

.PARAMETER PauseOnExit
    終了前に Enter キー待ちにします（ウィンドウがすぐ閉じないようにするため）。

.NOTES
    ファイル名: winget-upgrade-parallel.ps1
    作成者: 7rikazhexde
    作成日: 2026-12-17
    バージョン: 0.1.2
    - 失敗の原因を調べられるよう、パッケージごとに次のログを保存します。
        <Id>.log            winget の画面出力（診断ログの要点も追記）
        <Id>.winget-N.log   winget の詳細な診断ログ（--verbose-logs、N は試行回数）
        <Id>.installer-N.log インストーラー自身のログ（--log に対応したインストーラーのみ）
      「適用可能なアップグレードなし」の理由（インストール範囲の不一致など）は診断ログに出ます。
    - 実行には PowerShell 7 (pwsh) が必要です（ForEach-Object -Parallel を使用）。
      エクスプローラーの右クリック「PowerShell で実行」などで Windows PowerShell 5.1 から
      起動された場合は、pwsh の新しいウィンドウで自動的に再起動します（このとき管理者として起動）。
    - エクスプローラーから起動した場合は、結果を確認できるよう終了前に Enter キー待ちになります
      （-PauseOnExit で明示的に指定も可能）。
    - 管理者として実行することを推奨します。非管理者で実行すると、
      インストーラーごとの UAC 確認ダイアログが並列で複数表示されることがあります。
    - 一覧は winget CLI の表形式出力を解析して取得します（Microsoft.WinGet.Client モジュールとは
      結果が異なる場合があるため、普段使っている `winget upgrade` と同じ一覧を採用しています）。
    - UTF-8 (BOM 付き) で保存してください（日本語メッセージを含むため）。

.EXAMPLE
    .\winget-upgrade-parallel.ps1
    アップグレード可能なすべてのパッケージを 4 並列で更新します。

.EXAMPLE
    .\winget-upgrade-parallel.ps1 -ThrottleLimit 6 -ExcludeId Mozilla.Firefox
    Mozilla.Firefox を除外し、6 並列で更新します。

.EXAMPLE
    .\winget-upgrade-parallel.ps1 -ListOnly
    対象一覧の確認のみ行います。
#>
[CmdletBinding()]
param(
    [ValidateRange(1, 32)]
    [int]$ThrottleLimit = 4,
    [string[]]$ExcludeId = @(),
    [string[]]$SerialId = @('Microsoft.AppInstaller', 'Microsoft.PowerShell'),
    [switch]$SkipUnknown,
    [switch]$ListOnly,
    [ValidateRange(0, 20)]
    [int]$MaxRetry = 3,
    [ValidateRange(1, 600)]
    [int]$RetryDelaySec = 30,
    [string]$LogDirectory = (Join-Path $env:TEMP ("winget-upgrade-parallel\" + (Get-Date -Format 'yyyyMMdd-HHmmss'))),
    [switch]$PauseOnExit
)

if ($PSBoundParameters['Debug']) { $DebugPreference = 'Continue' }

# Arrays cannot cross a `pwsh -File` relaunch intact, so they travel as
# comma-joined strings; split them back here.
$ExcludeId = @($ExcludeId | ForEach-Object { $_ -split ',' } | Where-Object { $_ })
$SerialId  = @($SerialId  | ForEach-Object { $_ -split ',' } | Where-Object { $_ })

function Exit-Script {
    param([int]$Code = 0)
    if ($PauseOnExit) {
        Write-Host ''
        Read-Host 'Enter キーを押すと終了します' | Out-Null
    }
    exit $Code
}

$scriptPath = if ($PSCommandPath) { $PSCommandPath } else { $MyInvocation.MyCommand.Definition }

# Explorer's "Run with PowerShell" starts Windows PowerShell 5.1, which lacks
# ForEach-Object -Parallel. Relaunch under pwsh in a new window instead of
# failing (a #requires line would make that window vanish immediately).
if ($PSVersionTable.PSVersion.Major -lt 7) {
    $pwsh = Get-Command pwsh -ErrorAction SilentlyContinue
    if (-not $pwsh) {
        Write-Host 'PowerShell 7 (pwsh) が見つかりません。次のコマンドでインストールしてください:' -ForegroundColor Red
        Write-Host '  winget install --id Microsoft.PowerShell --source winget'
        $PauseOnExit = $true
        Exit-Script 1
    }

    $relaunchArgs = @('-NoProfile', '-ExecutionPolicy', 'RemoteSigned', '-File', "`"$scriptPath`"")
    foreach ($key in $PSBoundParameters.Keys) {
        $value = $PSBoundParameters[$key]
        if ($value -is [switch]) {
            if ($value.IsPresent) { $relaunchArgs += "-$key" }
        } elseif ($value -is [array]) {
            $relaunchArgs += "-$key", "`"$($value -join ',')`""
        } else {
            $relaunchArgs += "-$key", "`"$value`""
        }
    }
    # The new window would otherwise close as soon as the run finishes.
    if (-not $PSBoundParameters.ContainsKey('PauseOnExit')) { $relaunchArgs += '-PauseOnExit' }

    Write-Debug "relaunch: $($pwsh.Source) $($relaunchArgs -join ' ')"

    $isAdmin51 = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
        [Security.Principal.WindowsBuiltInRole]::Administrator)
    try {
        if ($isAdmin51) {
            Start-Process -FilePath $pwsh.Source -ArgumentList $relaunchArgs -ErrorAction Stop
        } else {
            # One UAC prompt up front avoids a prompt per installer later.
            Start-Process -FilePath $pwsh.Source -ArgumentList $relaunchArgs -Verb RunAs -ErrorAction Stop
        }
    } catch {
        Write-Warning '管理者として起動できなかったため、通常権限で起動します。'
        Start-Process -FilePath $pwsh.Source -ArgumentList $relaunchArgs
    }
    exit 0
}

# Launched straight from Explorer under pwsh (e.g. "Run with PowerShell 7"):
# keep the window open so the results can be read.
if (-not $PauseOnExit) {
    $parent = (Get-Process -Id $PID -ErrorAction SilentlyContinue).Parent
    if ($parent -and $parent.ProcessName -eq 'explorer') { $PauseOnExit = $true }
}

# winget writes UTF-8; without this, Japanese output captured from the native
# process is decoded with the OEM code page and becomes mojibake in logs.
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8

if (-not (Get-Command winget -ErrorAction SilentlyContinue)) {
    Write-Error 'winget が見つかりません。App Installer (Microsoft.AppInstaller) をインストールしてください。'
    Exit-Script 1
}

$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole(
    [Security.Principal.WindowsBuiltInRole]::Administrator)
if (-not $isAdmin) {
    Write-Warning '管理者として実行されていません。インストーラーごとに UAC の確認が表示される場合があります。'
}

function Get-WingetUpgradeList {
    [CmdletBinding()]
    param([switch]$IncludeUnknown)

    $wingetArgs = @('upgrade', '--accept-source-agreements', '--disable-interactivity')
    if ($IncludeUnknown) { $wingetArgs += '--include-unknown' }

    $lines = & winget @wingetArgs 2>&1 | ForEach-Object { "$_" }

    # Parse from the right: Id / Version / Available / Source never contain spaces
    # (except an "< x.y" style version), while Name can. Column offsets are not
    # reliable because CJK names are padded by display width, not char count.
    $rowPattern = '^(?<Name>.+)\s+(?<Id>\S+)\s+(?<Version>(?:[<>]\s+)?\S+)\s+(?<Available>\S+)\s+(?<Source>\S+)\s*$'

    $inTable = $false
    foreach ($rawLine in $lines) {
        # Drop spinner/progress fragments that precede a carriage return.
        $line = ($rawLine -split "`r")[-1]
        Write-Debug "winget: $line"

        if (-not $inTable) {
            if ($line -match '^-{10,}\s*$') { $inTable = $true }
            continue
        }

        # The first table ends at the summary line; any later table lists
        # packages that need explicit targeting, which --all also skips.
        if ($line -notmatch $rowPattern) { break }

        [pscustomobject]@{
            Name      = $Matches['Name'].Trim()
            Id        = $Matches['Id']
            Version   = $Matches['Version']
            Available = $Matches['Available']
            Source    = $Matches['Source']
        }
    }
}

Write-Host 'アップグレード可能なパッケージを確認しています...' -ForegroundColor Cyan
$packages = @(Get-WingetUpgradeList -IncludeUnknown:(-not $SkipUnknown))

# winget truncates long values with an ellipsis; such an Id cannot be targeted.
$truncated = @($packages | Where-Object { $_.Id -match '…$' })
foreach ($p in $truncated) {
    Write-Warning "ID が省略表示されているためスキップします: $($p.Name) ($($p.Id))"
}

$packages = @($packages | Where-Object { $_.Id -notmatch '…$' -and $_.Id -notin $ExcludeId })

if ($packages.Count -eq 0) {
    Write-Host 'アップグレード可能なパッケージはありません。' -ForegroundColor Green
    Exit-Script 0
}

$parallelTargets = @($packages | Where-Object { $_.Id -notin $SerialId })
$serialTargets   = @($packages | Where-Object { $_.Id -in $SerialId })

Write-Host ''
Write-Host "対象: $($packages.Count) 件（並列 $($parallelTargets.Count) 件 / 最後に順次 $($serialTargets.Count) 件）" -ForegroundColor Cyan
$packages | Format-Table Name, Id, Version, Available, Source -AutoSize | Out-Host

if ($ListOnly) { Exit-Script 0 }

New-Item -ItemType Directory -Path $LogDirectory -Force | Out-Null
Write-Host "ログ保存先: $LogDirectory" -ForegroundColor DarkGray
Write-Host ''

# Kept as a string so the same logic runs inside parallel
# runspaces (which cannot see this script's functions) and serially.
$upgradeOne = {
    param($Package, $LogDirectory, $MaxRetry, $RetryDelaySec)

    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
    $safeName = $Package.Id -replace '[\\/:*?"<>|]', '_'
    $logPath = Join-Path $LogDirectory "$safeName.log"
    # winget's own diagnostic logs cannot be redirected per run; they always land
    # here, one file per winget process, so they are located and copied afterwards.
    $diagDir = Join-Path $env:LOCALAPPDATA 'Packages\Microsoft.DesktopAppInstaller_8wekyb3d8bbwe\LocalState\DiagOutputDir'
    $idPattern = '--id\s+"?' + [regex]::Escape($Package.Id) + '"?(\s|$)'

    $started = Get-Date
    Write-Host "[開始] $($Package.Id)  $($Package.Version) -> $($Package.Available)"

    $attempt = 0
    $reason = $null
    $diagLogs = @()
    do {
        $attempt++
        if ($attempt -gt 1) {
            Write-Host "[再試行] $($Package.Id)  別のインストールが進行中のため $RetryDelaySec 秒待機します ($attempt/$($MaxRetry + 1))" -ForegroundColor Yellow
            Start-Sleep -Seconds $RetryDelaySec
        }

        $installerLog = Join-Path $LogDirectory "$safeName.installer-$attempt.log"
        # --log is the installer's own log (MSI and some exe installers honor it);
        # --verbose-logs makes winget's diagnostic log record why an installer
        # was rejected, e.g. a scope or architecture mismatch.
        $wingetArgs = @(
            'upgrade', '--id', $Package.Id, '--exact', '--source', $Package.Source,
            '--silent', '--include-unknown', '--disable-interactivity',
            '--accept-package-agreements', '--accept-source-agreements',
            '--verbose-logs', '--log', $installerLog
        )

        $attemptStarted = Get-Date
        $output = & winget @wingetArgs 2>&1 | ForEach-Object { ("$_" -split "`r")[-1] }
        $exitCode = $LASTEXITCODE
        Add-Content -Path $logPath -Value (@("===== attempt $attempt  exit=$exitCode =====") + $output) -Encoding utf8

        if (Test-Path $diagDir) {
            $diagSource = Get-ChildItem -Path $diagDir -Filter '*.log' -File -ErrorAction SilentlyContinue |
                Where-Object { $_.LastWriteTime -ge $attemptStarted.AddSeconds(-2) } |
                Where-Object { (Get-Content -Path $_.FullName -TotalCount 5 -ErrorAction SilentlyContinue) -match $idPattern } |
                Sort-Object LastWriteTime -Descending |
                Select-Object -First 1
            if ($diagSource) {
                $diagCopy = Join-Path $LogDirectory "$safeName.winget-$attempt.log"
                Copy-Item -Path $diagSource.FullName -Destination $diagCopy -Force
                $diagLogs += $diagCopy

                # Surface the lines that explain a failure so the main log is
                # enough on its own for the common cases.
                $keyLines = @(Select-String -Path $diagCopy -Pattern 'not applicable|<E>' | ForEach-Object { $_.Line })
                if ($keyLines.Count -gt 0) {
                    Add-Content -Path $logPath -Value (@('--- winget 診断ログの要点 ---') + $keyLines) -Encoding utf8
                    # "not applicable" names the concrete cause; the <E> line is
                    # often just a generic "Terminating context" trace.
                    $best = @($keyLines | Where-Object { $_ -match 'not applicable' }) + $keyLines | Select-Object -First 1
                    $reason = ($best -replace '^.*?\[\w+\s*\]\s*', '')
                }
                Add-Content -Path $logPath -Value "winget 診断ログ: $diagCopy" -Encoding utf8
            }
        }
        if (Test-Path $installerLog) {
            Add-Content -Path $logPath -Value "インストーラーのログ: $installerLog" -Encoding utf8
        }

        # 1618 = ERROR_INSTALL_ALREADY_RUNNING: Windows Installer allows only one
        # MSI transaction at a time, so concurrent MSI upgrades collide.
        $busy = ($exitCode -ne 0) -and (($output -join "`n") -match '\b1618\b')
    } while ($busy -and $attempt -le $MaxRetry)

    $elapsed = (Get-Date) - $started
    $ok = $exitCode -eq 0
    if ($ok) { $reason = $null }
    $color = if ($ok) { 'Green' } else { 'Red' }
    $label = if ($ok) { '[完了]' } else { '[失敗]' }
    Write-Host ("{0} {1}  ({2:mm\:ss})" -f $label, $Package.Id, $elapsed) -ForegroundColor $color

    [pscustomobject]@{
        Id       = $Package.Id
        Result   = if ($ok) { '成功' } else { '失敗' }
        ExitCode = '0x{0:X8}' -f $exitCode
        Attempts = $attempt
        Elapsed  = '{0:mm\:ss}' -f $elapsed
        Log      = $logPath
        DiagLogs = $diagLogs
        Reason   = $reason
    }
}.ToString()

# Refresh sources once up front so parallel processes don't all contend for
# the source update lock at the same time.
Write-Debug 'winget source update'
& winget source update --disable-interactivity *> $null

$totalStarted = Get-Date
$results = [System.Collections.Generic.List[object]]::new()

if ($parallelTargets.Count -gt 0) {
    $parallelTargets | ForEach-Object -ThrottleLimit $ThrottleLimit -Parallel {
        $sb = [scriptblock]::Create($using:upgradeOne)
        & $sb $_ $using:LogDirectory $using:MaxRetry $using:RetryDelaySec
    } | ForEach-Object { $results.Add($_) }
}

foreach ($p in $serialTargets) {
    $sb = [scriptblock]::Create($upgradeOne)
    $results.Add((& $sb $p $LogDirectory $MaxRetry $RetryDelaySec))
}

$totalElapsed = (Get-Date) - $totalStarted
$failed = @($results | Where-Object Result -eq '失敗')

Write-Host ''
Write-Host ("===== 結果（合計 {0:hh\:mm\:ss}）=====" -f $totalElapsed) -ForegroundColor Cyan
$results | Sort-Object Result, Id | Format-Table Id, Result, ExitCode, Attempts, Elapsed -AutoSize | Out-Host

if ($failed.Count -gt 0) {
    Write-Host "失敗: $($failed.Count) 件。詳細は各ログを確認してください。" -ForegroundColor Red
    foreach ($f in $failed) {
        Write-Host ''
        Write-Host "  $($f.Id)" -ForegroundColor Red
        if ($f.Reason) { Write-Host "    原因(winget): $($f.Reason)" -ForegroundColor Yellow }
        Write-Host "    ログ: $($f.Log)" -ForegroundColor DarkGray
        foreach ($d in $f.DiagLogs) { Write-Host "    winget 診断ログ: $d" -ForegroundColor DarkGray }
    }
    Exit-Script 1
}

Write-Host 'すべてのアップグレードが完了しました。' -ForegroundColor Green
Exit-Script 0

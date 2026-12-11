# Set-TouchpadCurve.ps1
# Reads or changes the Windows pointer acceleration curve (SmoothMouseXCurve / SmoothMouseYCurve).
# Precision touchpads use this curve too. No admin rights needed.
# Changes take effect after you sign out of Windows and sign back in.
#
# Usage:
#   .\Set-TouchpadCurve.ps1                                  # show the current curve
#   .\Set-TouchpadCurve.ps1 -FromFit recordings\latest-fit.json   # apply a result from Fit-MacCurve.py
#   .\Set-TouchpadCurve.ps1 -XPoints a,b,c,d -YPoints e,f,g,h     # apply 4 custom points (curve units)
#   .\Set-TouchpadCurve.ps1 -Gain 1.0,3.31,4.92,11.09             # set gains at the Windows default X points
#   .\Set-TouchpadCurve.ps1 -Restore                              # Windows default curve
#   .\Set-TouchpadCurve.ps1 -RestoreBackup                        # exactly what you had before the first change

param(
    [string]$FromFit,
    [double[]]$XPoints,
    [double[]]$YPoints,
    [double[]]$Gain,
    [switch]$Restore,
    [switch]$RestoreBackup,
    [ValidateSet(0, 1)][int]$HonorMouseAccel = -1
)

$ErrorActionPreference = 'Stop'
$mouseKey = 'HKCU:\Control Panel\Mouse'
$tpKey    = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\PrecisionTouchPad'
$backup   = Join-Path $PSScriptRoot 'backup-original.txt'

# Windows default curve, 16.16 fixed point (X = pointer device speed, Y = cursor speed).
$xDefault = @(0x6E15, 0x14000, 0x3DC29, 0x280000)
$yDefault = @(0x111FD, 0x42400, 0x12FC00, 0x1BBC000)

function ConvertTo-CurveBytes([long[]]$points) {
    $bytes = New-Object byte[] 40   # the first point is always 0,0
    for ($i = 0; $i -lt 4; $i++) { [BitConverter]::GetBytes([long]$points[$i]).CopyTo($bytes, 8 * ($i + 1)) }
    return , $bytes
}

function Get-CurrentCurve {
    $m = Get-ItemProperty $mouseKey
    $x = $m.SmoothMouseXCurve; $y = $m.SmoothMouseYCurve
    for ($i = 1; $i -le 4; $i++) {
        $xv = [BitConverter]::ToInt64($x, 8 * $i) / 65536; $yv = [BitConverter]::ToInt64($y, 8 * $i) / 65536
        [pscustomobject]@{ Point = $i; X = [math]::Round($xv, 4); Y = [math]::Round($yv, 4); Gain = [math]::Round($yv / $xv, 2) }
    }
}

$changing = $FromFit -or $XPoints -or $YPoints -or $Gain -or $Restore -or $RestoreBackup -or ($HonorMouseAccel -ge 0)
if (-not $changing) {
    Write-Host 'Current curve (gain = Y / X):'
    Get-CurrentCurve | Format-Table -AutoSize | Out-String | Write-Host
    $isDefault = -not (Compare-Object ((Get-ItemProperty $mouseKey).SmoothMouseYCurve) ([byte[]](ConvertTo-CurveBytes $yDefault)))
    Write-Host ("This is {0}." -f ($(if ($isDefault) { 'the Windows default' } else { 'a custom curve' })))
    return
}

# Back up the current values once, before the first change.
if (-not (Test-Path $backup)) {
    $m = Get-ItemProperty $mouseKey
    $t = Get-ItemProperty $tpKey -ErrorAction SilentlyContinue
    @(
        "SmoothMouseXCurve=" + (($m.SmoothMouseXCurve | ForEach-Object { '{0:X2}' -f $_ }) -join ' ')
        "SmoothMouseYCurve=" + (($m.SmoothMouseYCurve | ForEach-Object { '{0:X2}' -f $_ }) -join ' ')
        "MouseSpeed=$($m.MouseSpeed)"
        "HonorMouseAccelSetting=$($t.HonorMouseAccelSetting)"
    ) | Out-File $backup -Encoding utf8
    Write-Host "Saved your original settings to $backup"
}

$x = $xDefault
if ($RestoreBackup) {
    if (-not (Test-Path $backup)) { throw "No backup file found at $backup" }
    $vals = @{}
    Get-Content $backup | ForEach-Object { $k, $v = $_ -split '=', 2; $vals[$k] = $v }
    $toBytes = { param($s) [byte[]]($s -split ' ' | ForEach-Object { [Convert]::ToByte($_, 16) }) }
    Set-ItemProperty $mouseKey -Name SmoothMouseXCurve -Type Binary -Value (& $toBytes $vals['SmoothMouseXCurve'])
    Set-ItemProperty $mouseKey -Name SmoothMouseYCurve -Type Binary -Value (& $toBytes $vals['SmoothMouseYCurve'])
    if ($vals['MouseSpeed']) { Set-ItemProperty $mouseKey -Name MouseSpeed -Value $vals['MouseSpeed'] }
    if ($vals['HonorMouseAccelSetting'] -match '^\d+$') {
        Set-ItemProperty $tpKey -Name HonorMouseAccelSetting -Type DWord -Value ([int]$vals['HonorMouseAccelSetting'])
    }
    Write-Host 'Restored your original settings from the backup.'
    Write-Host 'Sign out of Windows and sign back in to apply.'
    return
}
elseif ($Restore) {
    $y = $yDefault
    Write-Host 'Restoring the Windows default curve.'
}
elseif ($FromFit -or $XPoints -or $YPoints) {
    if ($FromFit) {
        $fit = Get-Content $FromFit -Raw | ConvertFrom-Json
        $XPoints = [double[]]$fit.x_points; $YPoints = [double[]]$fit.y_points
        Write-Host ("Applying the curve from {0} (made {1}; expected difference from the Mac: about {2}%)." -f $FromFit, $fit.created, $fit.predicted_difference_pct)
        $now = (Get-ItemProperty $tpKey -ErrorAction SilentlyContinue).CursorSpeed
        if ($null -ne $now -and $fit.cursor_speed -ne $now) {
            Write-Warning "Your touchpad cursor speed is now $now, but the curve was made at $($fit.cursor_speed). Set it back to $($fit.cursor_speed) in Settings, or record again."
        }
    }
    if ($XPoints.Count -ne 4 -or $YPoints.Count -ne 4) { throw 'Give exactly 4 XPoints and 4 YPoints.' }
    for ($i = 1; $i -lt 4; $i++) {
        if ($XPoints[$i] -le $XPoints[$i - 1] -or $YPoints[$i] -le $YPoints[$i - 1]) { throw 'XPoints and YPoints must both increase.' }
    }
    $x = for ($i = 0; $i -lt 4; $i++) { [long][math]::Round($XPoints[$i] * 65536) }
    $y = for ($i = 0; $i -lt 4; $i++) { [long][math]::Round($YPoints[$i] * 65536) }
}
elseif ($Gain) {
    if ($Gain.Count -ne 4) { throw 'Give exactly 4 gain values.' }
    $y = for ($i = 0; $i -lt 4; $i++) { [long][math]::Round($xDefault[$i] * $Gain[$i]) }
}

if ($y) {
    Set-ItemProperty $mouseKey -Name SmoothMouseXCurve -Type Binary -Value (ConvertTo-CurveBytes $x)
    Set-ItemProperty $mouseKey -Name SmoothMouseYCurve -Type Binary -Value (ConvertTo-CurveBytes $y)
    # "Enhance pointer precision" on (the Windows default). The curve is only used when it is on.
    Set-ItemProperty $mouseKey -Name MouseSpeed -Value '1'
    Get-CurrentCurve | Format-Table -AutoSize | Out-String | Write-Host
}
if ($HonorMouseAccel -ge 0) {
    Set-ItemProperty $tpKey -Name HonorMouseAccelSetting -Type DWord -Value $HonorMouseAccel
    Write-Host "HonorMouseAccelSetting = $HonorMouseAccel"
}
Write-Host 'Done. Sign out of Windows and sign back in to apply.'

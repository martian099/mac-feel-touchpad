# MacFeel.ps1 - guided menu for mac-feel-touchpad.
# Start it by double-clicking Start-MacFeel.cmd. You can also run one step directly:
#   .\MacFeel.ps1 -Action Check | Record | Fit | Apply | Undo

param(
    [ValidateSet('Menu', 'Check', 'Record', 'Fit', 'Apply', 'Undo')]
    [string]$Action = 'Menu'
)

$ErrorActionPreference = 'Stop'
$Root         = $PSScriptRoot
$RecDir       = Join-Path $Root 'recordings'
$SettingsFile = Join-Path $RecDir 'settings.json'
$FitFile      = Join-Path $RecDir 'latest-fit.json'
$TpKey        = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\PrecisionTouchPad'
New-Item -ItemType Directory -Force $RecDir | Out-Null

# Mac "Tracking speed" slider: position (1 = slowest, 10 = fastest) -> macOS value.
$Slider = @{ 1 = 0; 2 = 0.125; 3 = 0.5; 4 = 0.6875; 5 = 0.875; 6 = 1; 7 = 1.5; 8 = 2; 9 = 2.5; 10 = 3 }
$MacModels = [ordered]@{
    '1' = @('mbp16', 'MacBook Pro 16-inch')
    '2' = @('mbp14', 'MacBook Pro 14-inch')
    '3' = @('mba13', 'MacBook Air 13-inch')
    '4' = @('mba15', 'MacBook Air 15-inch')
}

function Write-Title([string]$t) { Write-Host ''; Write-Host "=== $t ===" -ForegroundColor Cyan }
function Wait-Enter([string]$msg = 'Press Enter to continue') { [void](Read-Host $msg) }
function Ask([string]$question, [string]$default) {
    $a = Read-Host "$question [$default]"
    if ([string]::IsNullOrWhiteSpace($a)) { return $default } else { return $a.Trim() }
}
function Get-Recordings { @(Get-ChildItem $RecDir -Filter 'touchpad-log-*.csv' -ErrorAction SilentlyContinue | Where-Object { Test-Path ($_.FullName -replace '\.csv$', '.json') } | Sort-Object Name) }
function Get-Uv {
    $c = Get-Command uv -ErrorAction SilentlyContinue
    if ($c) { return $c.Source }
    $p = Join-Path $env:USERPROFILE '.local\bin\uv.exe'
    if (Test-Path $p) { return $p }
    return $null
}
function Get-Settings {
    $s = [ordered]@{ mac_scaling = 0.6875; mac_model = 'mbp16'; match = 'screen'; mac_screen_mm = $null; mac_points_wide = $null }
    if (Test-Path $SettingsFile) {
        $j = Get-Content $SettingsFile -Raw | ConvertFrom-Json
        foreach ($k in @($s.Keys)) { if ($null -ne $j.$k) { $s[$k] = $j.$k } }
    }
    return $s
}
function Invoke-SignOutPrompt {
    Write-Host ''
    Write-Host 'The new curve starts working after you sign out of Windows and sign back in.' -ForegroundColor Yellow
    $a = Read-Host 'Sign out now? Save your work in other apps first. Type Y to sign out, or press Enter to do it later'
    if ($a -match '^[Yy]') { & shutdown.exe /l }
}

function Test-PrecisionTouchpad {
    # Counts Raw Input devices that report as a precision touchpad (HID usage page 0x0D, usage 0x05).
    if (-not ('PtpProbe' -as [type])) {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class PtpProbe {
    [StructLayout(LayoutKind.Sequential)] struct RAWINPUTDEVICELIST { public IntPtr hDevice; public uint dwType; }
    [StructLayout(LayoutKind.Explicit, Size = 32)] struct RID_DEVICE_INFO {
        [FieldOffset(0)] public uint cbSize; [FieldOffset(4)] public uint dwType;
        [FieldOffset(20)] public ushort usUsagePage; [FieldOffset(22)] public ushort usUsage; }
    [DllImport("user32.dll")] static extern uint GetRawInputDeviceList([Out] RAWINPUTDEVICELIST[] list, ref uint num, uint size);
    [DllImport("user32.dll")] static extern uint GetRawInputDeviceInfo(IntPtr h, uint cmd, ref RID_DEVICE_INFO info, ref uint size);
    public static int Count() {
        uint n = 0, sz = (uint)Marshal.SizeOf(typeof(RAWINPUTDEVICELIST));
        GetRawInputDeviceList(null, ref n, sz);
        var list = new RAWINPUTDEVICELIST[n];
        if (GetRawInputDeviceList(list, ref n, sz) == unchecked((uint)-1)) return -1;
        int found = 0;
        foreach (var d in list) {
            if (d.dwType != 2) continue;
            var info = new RID_DEVICE_INFO(); info.cbSize = 32; uint isz = 32;
            if (GetRawInputDeviceInfo(d.hDevice, 0x2000000b, ref info, ref isz) == unchecked((uint)-1)) continue;
            if (info.usUsagePage == 0x0D && info.usUsage == 0x05) found++;
        }
        return found;
    }
}
'@
    }
    return [PtpProbe]::Count() -gt 0
}

function Invoke-Check {
    Write-Title 'Check'
    $ok = $true
    $tp = Test-PrecisionTouchpad
    if ($tp) { Write-Host '[ok]   Precision touchpad found.' -ForegroundColor Green }
    else { Write-Host '[??]   No precision touchpad found. This tool only works with a Windows precision touchpad.' -ForegroundColor Yellow; $ok = $false }

    $honor = (Get-ItemProperty $TpKey -ErrorAction SilentlyContinue).HonorMouseAccelSetting
    if ($honor -eq 1) { Write-Host '[!!]   HonorMouseAccelSetting is 1. Run: .\Set-TouchpadCurve.ps1 -HonorMouseAccel 0, then sign out.' -ForegroundColor Yellow; $ok = $false }
    else { Write-Host '[ok]   Touchpad uses the pointer curve (HonorMouseAccelSetting = 0).' -ForegroundColor Green }

    $speed = (Get-ItemProperty $TpKey -ErrorAction SilentlyContinue).CursorSpeed
    Write-Host "[info] Touchpad cursor speed: $speed (keep it the same while recording and afterwards)."

    $uv = Get-Uv
    if ($uv) { Write-Host '[ok]   uv (runs the calculation) is installed.' -ForegroundColor Green }
    else {
        Write-Host '[!!]   uv is not installed. It is needed for the "Calculate" step.' -ForegroundColor Yellow
        $a = Read-Host 'Install uv now from astral.sh (official installer, no admin needed)? Type Y to install'
        if ($a -match '^[Yy]') {
            & powershell -NoProfile -ExecutionPolicy Bypass -Command 'irm https://astral.sh/uv/install.ps1 | iex'
            if (Get-Uv) { Write-Host '[ok]   uv installed.' -ForegroundColor Green } else { $ok = $false }
        }
        else { $ok = $false }
    }

    Write-Host ("[info] Recordings so far: {0} (2 or more recommended)." -f (Get-Recordings).Count)
    Write-Host '[info] Current pointer curve:'
    & (Join-Path $Root 'Set-TouchpadCurve.ps1')
    if ($ok) { Write-Host 'All set.' -ForegroundColor Green }
}

function Invoke-Record {
    Write-Title 'Record your touchpad'
    Write-Host 'A small window will count down 40 seconds. During that time:'
    Write-Host '  - Use ONE finger only.'
    Write-Host '  - Make many short strokes in all directions, then lift your finger.'
    Write-Host '  - Mix very slow crawls, medium moves and fast flicks.'
    Write-Host '  - The cursor jumps back to the middle each time you lift. That is normal.'
    Write-Host 'Nothing is changed on your PC. The recording only contains finger and cursor positions.'
    Wait-Enter 'Press Enter to start recording'
    & powershell -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Root 'Record-Touchpad.ps1') -OutDir $RecDir
    $n = (Get-Recordings).Count
    Write-Host ("You have {0} recording(s). {1}" -f $n, $(if ($n -lt 2) { 'Record once more for a better result.' } else { 'You can now run "Calculate".' }))
}

function Invoke-Fit {
    Write-Title 'Calculate a Mac-like curve'
    $recs = Get-Recordings
    if ($recs.Count -eq 0) { Write-Host 'No recordings yet. Run "Record" first (twice is best).' -ForegroundColor Yellow; return }
    $uv = Get-Uv
    if (-not $uv) { Write-Host 'uv is not installed. Run "Check" first, it can install uv for you.' -ForegroundColor Yellow; return }
    $s = Get-Settings

    Write-Host ''
    Write-Host 'Which Mac do you want to copy?'
    $MacModels.GetEnumerator() | ForEach-Object { Write-Host ("  {0}) {1}" -f $_.Key, $_.Value[1]) }
    Write-Host '  5) Other (you type the screen size)'
    $cur = ($MacModels.GetEnumerator() | Where-Object { $_.Value[0] -eq $s.mac_model } | Select-Object -First 1).Key
    if ($s.mac_screen_mm) { $cur = '5' }
    if (-not $cur) { $cur = '1' }
    $m = Ask 'Choose 1-5' $cur
    if ($m -eq '5') {
        $s.mac_model = 'mbp16'
        $s.mac_screen_mm = [double](Ask 'Mac screen width in mm' $(if ($s.mac_screen_mm) { $s.mac_screen_mm } else { '345.6' }))
        $s.mac_points_wide = [double](Ask 'Mac display "looks like" width (System Settings > Displays), e.g. 1728' $(if ($s.mac_points_wide) { $s.mac_points_wide } else { '1728' }))
    }
    elseif ($MacModels.Contains($m)) { $s.mac_model = $MacModels[$m][0]; $s.mac_screen_mm = $null; $s.mac_points_wide = $null }

    Write-Host ''
    Write-Host 'Mac tracking speed. On the Mac: System Settings > Trackpad > Tracking speed.'
    Write-Host 'Count the slider position from the left: 1 = slowest ... 10 = fastest (macOS default is 4).'
    Write-Host 'Or type the exact value from Terminal: defaults read -g com.apple.trackpad.scaling (e.g. 2.5)'
    $curPos = ($Slider.GetEnumerator() | Where-Object { [double]$_.Value -eq [double]$s.mac_scaling } | Select-Object -First 1).Key
    $a = Ask 'Slider position 1-10, or exact value with a decimal point' $(if ($curPos) { "$curPos" } else { "$($s.mac_scaling)" })
    if ($a -match '^\d+$' -and $Slider.ContainsKey([int]$a)) { $s.mac_scaling = $Slider[[int]$a] }
    elseif (($null -ne ($a -as [double])) -and ([double]$a -ge 0) -and ([double]$a -le 3)) { $s.mac_scaling = [double]$a }
    else { Write-Host "Did not understand '$a'; using $($s.mac_scaling)." -ForegroundColor Yellow }

    Write-Host ''
    Write-Host 'How should distances match?'
    Write-Host '  1) Same share of the screen as on the Mac (recommended; feels right when the screens differ in size)'
    Write-Host '  2) Same physical distance as on the Mac'
    $mm = Ask 'Choose 1-2' $(if ($s.match -eq 'mm') { '2' } else { '1' })
    $s.match = if ($mm -eq '2') { 'mm' } else { 'screen' }
    $s | ConvertTo-Json | Out-File $SettingsFile -Encoding utf8

    $fitArgs = @('run', (Join-Path $Root 'Fit-MacCurve.py')) + ($recs | ForEach-Object { $_.FullName }) +
        @('--mac-scaling', "$($s.mac_scaling)", '--mac-model', $s.mac_model, '--match', $s.match, '--out', $FitFile)
    if ($s.mac_screen_mm) { $fitArgs += @('--mac-screen-mm', "$($s.mac_screen_mm)", '--mac-points-wide', "$($s.mac_points_wide)") }
    Write-Host ''
    Write-Host 'Calculating (the first time, uv downloads a few Python packages; this can take a minute)...'
    & $uv @fitArgs
    if ($LASTEXITCODE -ne 0) { Write-Host 'The calculation did not finish. See the message above.' -ForegroundColor Yellow; return }
    $png = [IO.Path]::ChangeExtension($FitFile, '.png')
    if (Test-Path $png) { Start-Process $png }
    Write-Host ''
    Write-Host 'A chart opened: black = the Mac, red = your touchpad with the new curve. Next step: "Apply".' -ForegroundColor Green
}

function Invoke-Apply {
    Write-Title 'Apply the calculated curve'
    if (-not (Test-Path $FitFile)) { Write-Host 'Nothing calculated yet. Run "Calculate" first.' -ForegroundColor Yellow; return }
    $fit = Get-Content $FitFile -Raw | ConvertFrom-Json
    Write-Host ("Calculated {0}: Mac {1}, tracking speed {2}, expected difference about {3}%." -f $fit.created, $fit.mac_model, $fit.mac_scaling, $fit.predicted_difference_pct)
    Write-Host 'Your original settings are saved the first time you apply, so you can always undo.'
    $honor = (Get-ItemProperty $TpKey -ErrorAction SilentlyContinue).HonorMouseAccelSetting
    if ($honor -eq 1) {
        Write-Host 'Note: the hidden setting HonorMouseAccelSetting is 1, so the touchpad may ignore the curve.' -ForegroundColor Yellow
        Write-Host 'Applying will also set it back to 0 (the Windows default).' -ForegroundColor Yellow
    }
    $a = Read-Host 'Type Y to apply'
    if ($a -notmatch '^[Yy]') { Write-Host 'Not applied.'; return }
    if ($honor -eq 1) { & (Join-Path $Root 'Set-TouchpadCurve.ps1') -FromFit $FitFile -HonorMouseAccel 0 }
    else { & (Join-Path $Root 'Set-TouchpadCurve.ps1') -FromFit $FitFile }
    Invoke-SignOutPrompt
}

function Invoke-Undo {
    Write-Title 'Undo'
    Write-Host '  1) Windows default curve'
    Write-Host '  2) Exactly what I had before I first used this tool'
    $a = Ask 'Choose 1-2 (or press Enter to cancel)' ''
    if ($a -eq '1') { & (Join-Path $Root 'Set-TouchpadCurve.ps1') -Restore; Invoke-SignOutPrompt }
    elseif ($a -eq '2') { & (Join-Path $Root 'Set-TouchpadCurve.ps1') -RestoreBackup; Invoke-SignOutPrompt }
    else { Write-Host 'Cancelled.' }
}

function Invoke-Clear {
    $n = (Get-Recordings).Count
    $a = Read-Host "Delete all $n recordings? Type Y to delete"
    if ($a -match '^[Yy]') {
        Get-ChildItem $RecDir -Filter 'touchpad-log-*' | Remove-Item -Confirm:$false
        Write-Host 'Recordings deleted.'
    }
}

switch ($Action) {
    'Check' { Invoke-Check; return }
    'Record' { Invoke-Record; return }
    'Fit' { Invoke-Fit; return }
    'Apply' { Invoke-Apply; return }
    'Undo' { Invoke-Undo; return }
}

Write-Host 'mac-feel-touchpad: make your Windows touchpad feel like a MacBook trackpad.' -ForegroundColor Cyan
while ($true) {
    Write-Host ''
    Write-Host ("Recordings: {0}   Calculated curve: {1}" -f (Get-Recordings).Count, $(if (Test-Path $FitFile) { 'yes' } else { 'no' }))
    Write-Host '  1) Check        - is this PC ready?'
    Write-Host '  2) Record       - record your touchpad for 40 seconds (do it twice)'
    Write-Host '  3) Calculate    - work out the Mac-like curve'
    Write-Host '  4) Apply        - use the new curve'
    Write-Host '  5) Undo         - go back to the Windows default or your original settings'
    Write-Host '  6) Delete recordings (do this if you change the touchpad cursor speed)'
    Write-Host '  Q) Quit'
    $c = Read-Host 'Choose'
    try {
        switch ($c.Trim().ToUpper()) {
            '1' { Invoke-Check }
            '2' { Invoke-Record }
            '3' { Invoke-Fit }
            '4' { Invoke-Apply }
            '5' { Invoke-Undo }
            '6' { Invoke-Clear }
            'Q' { return }
            default { Write-Host 'Please type 1-6 or Q.' }
        }
    }
    catch { Write-Host "Something went wrong: $($_.Exception.Message)" -ForegroundColor Red }
}

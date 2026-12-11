# How mac-feel-touchpad works

This document is for technical readers. The [README](README.md) explains how to use the tool.

## Overview

| File | Role |
|---|---|
| `Record-Touchpad.ps1` | Logs raw touchpad contacts (mm) and the cursor position (px). C# in Windows PowerShell 5.1 `Add-Type`. |
| `Fit-MacCurve.py` | Measures gain vs finger speed, fits a model of Windows' curve, designs a new curve to match the Mac. Run with `uv run` (inline script dependencies: polars, numpy, matplotlib). |
| `Set-TouchpadCurve.ps1` | Reads and writes the curve in the registry; backup, restore. |
| `MacFeel.ps1`, `Start-MacFeel.cmd` | Guided menu around the three scripts. |

Everything runs as the current user. No driver, no service, no admin rights.

## 1. The Windows side

### The curve

Windows' "Enhance pointer precision" acceleration is a piecewise-linear transfer function stored in
`HKCU\Control Panel\Mouse`:

- `SmoothMouseXCurve`: device speed points, `SmoothMouseYCurve`: cursor speed points.
- Each is 5 points × 8 bytes, 16.16 fixed point, little-endian. The first point is always (0, 0).
- Windows interpolates linearly between points and extends the last segment beyond the last point.
- `MouseSpeed` = 1 means "Enhance pointer precision" is on.
- Changes apply after signing out and back in.

The default X points are 0.43, 1.25, 3.86, 40; the default gains (Y/X) are 2.49, 3.31, 4.92, 11.09.

### Precision touchpads use this curve

Microsoft's [touchpad tuning guidelines](https://learn.microsoft.com/en-us/windows-hardware/design/component-guidelines/touchpad-tuning-guidelines)
document `HKCU\Software\Microsoft\Windows\CurrentVersion\PrecisionTouchPad\HonorMouseAccelSetting`:
with 0 (the default), "the mouse motion will always have acceleration applied"; with 1 it follows the
user's mouse acceleration setting. In testing on a Surface Pro 11, the touchpad followed the
SmoothMouse curve with `HonorMouseAccelSetting` = 0: setting all four gains to 10 made the cursor
dramatically faster. Online sources disagree on this point, so it is worth stating plainly.

The touchpad's own cursor speed slider (`PrecisionTouchPad\CursorSpeed`, 1–20) scales the result.
The fitted model below is only valid for the cursor speed used while recording.

### Reading the touchpad

`Record-Touchpad.ps1` registers for Raw Input on HID usage page 0x0D (digitizer), usage 0x05
(touch pad) with `RIDEV_INPUTSINK`, so it receives reports while not focused. For each device it
gets the preparsed data and the input value caps. Each finger is a link collection with X/Y values
(page 0x01, usages 0x30/0x31). Per report it reads tip switch (0x0D/0x42), contact ID (0x0D/0x51),
contact count (0x0D/0x54) and X/Y via `HidP_GetUsageValue`. Physical size per logical unit comes
from the value caps (physical min/max, unit, unit exponent; cm or inch).

The cursor position is read with `GetCursorPos` at each report. The process is per-monitor-v2 DPI
aware, so positions are physical pixels. The physical screen width comes from
`GetDpiForMonitor(MDT_RAW_DPI)` on the primary monitor. Each time the finger lifts, the cursor is
moved to the screen centre, so fast strokes rarely hit the screen edge.

On the Surface Pro 11: 0.05 mm per unit, 96 × 52 mm touchpad, about 145 reports per second, 5 finger
collections; the screen is 2880 px over about 274 mm.

Each recording is a CSV (one row per contact per report) plus a JSON file with the settings that
were active (curve, cursor speed, screen size, refresh rate).

## 2. Measuring gain

Only single-contact reports are used. The data is split into strokes (gap > 40 ms, new contact ID,
or a lift). The cursor lags the finger by a few reports; the lag (0–3 reports) is chosen by the best
correlation between finger and cursor step lengths. It was 1 report on the test device.

Within each stroke, windows are grown until the finger moved at least 0.8 mm or 120 ms passed.
Windows are dropped if the finger moved less than 0.3 mm, if they start within 60 ms of the stroke
start (the touchpad and Windows suppress the very start of a movement), or if the cursor came within
2 px of a screen edge. For each window:

- finger speed v = finger displacement / time (mm/s)
- gain = cursor displacement (mm on screen) / finger displacement (mm)

Gains are binned by finger speed (log-spaced bins, 1–1500 mm/s); each bin keeps the median and
interquartile range.

## 3. Modelling Windows

The measured gain is modelled as

    gain(v) = b · Y(a·v) / (a·v)

where Y is the piecewise-linear SmoothMouse curve active during the recording, a converts finger
speed to the curve's X units, and b converts the curve's output to screen mm per finger mm (it
absorbs the touchpad resolution, cursor speed, screen DPI and Windows' internal scaling). a is
found by grid search; for each a, log b is the weighted mean residual (weights √n). Several
recordings, even with different curves, are fitted jointly.

On the Surface Pro 11 the model fits to about 7% RMS, with a ≈ 0.028 curve units per mm/s and
b ≈ 0.95 (at cursor speed 16). Recordings at 60 Hz and 120 Hz gave the same a and b, so the screen
refresh rate does not change the curve. At a ≈ 0.028, Windows' default last point (X = 40) sits at
about 1,400 mm/s finger speed, which nobody reaches, so the default curve effectively has only
three usable bends.

## 4. The Mac side

macOS trackpad acceleration is open source: `IOHIDParametricAcceleration` in
[IOHIDFamily](https://github.com/apple-oss-distributions/IOHIDFamily)
(`IOHIDEventSystemPlugIns/IOHIDAccelerationAlgorithm.cpp`, `IOHIDAcceleration.cpp`). The device
publishes `HIDAccelCurves`, one curve per tracking-speed index; parameters between indices are
interpolated linearly. Each curve has three segments:

1. up to `TangentSpeedLinear`: f(x) = L·x + (P·x)² + (C·x)³ + (Q·x)⁴
2. up to `TangentSpeedParabolicRoot`: the tangent line at the end of segment 1
3. beyond: f(x) = √(m·x + c), tangent to segment 2

The input is x = (counts per event) · 67 / 400 (`FRAME_RATE` 67, resolution 400 counts per inch).
The output multiplier is f(x) · 96/67 / (counts per event) (`kCursorScale` = 96/67). So the gain is

    points per finger inch = 96 · f(x) / x

The curve data used here is the M1 Pro MacBook Pro's, exported by
[omarchy-trackpad-plus](https://github.com/davefano/omarchy-trackpad-plus)
(`tools/macos/profiles/MacBookPro18-3.json`, verified there against real strokes to ±1.4%). Its
event rate is about 123.4 per second. The tracking-speed indices are 0, 0.125, 0.5, 0.6875 (default),
0.875, 1, 1.5, 2, 2.5 and 3, which are the 10 positions of the Tracking speed slider. Other
Apple Silicon MacBooks have been reported to use the same curves; Intel Macs may differ.

As a check, at the default tracking speed this gives 3.8, 12.0 and 20.6 points per mm at 3, 150
and 300 mm/s, matching independently published values.

Points are converted to screen mm with the Mac's display: default "looks like" width / panel width
(16" MacBook Pro: 1728 pt / 345.6 mm = 5.0 pt/mm). Presets exist for the 14" and 16" MacBook Pro and
13" and 15" MacBook Air; `--mac-screen-mm` and `--mac-points-wide` override them.

## 5. Designing the new curve

The target is the Mac gain, either in physical mm (`--match mm`) or scaled by
(this screen's width / Mac screen width) (`--match screen`, the default). Screen-fraction matching
was chosen after physical-mm matching felt jumpy and overshot on a smaller 13" screen.

The new curve has 4 free points (8 numbers).

**Steepness.** Matching the average gain is not enough. Define steepness as
d log(cursor speed) / d log(finger speed). The Mac curve is smooth, and its steepness stays near
1.3–2 at every speed: doubling finger speed makes the cursor about 4× faster. Windows' curve is
4 straight pieces in (device speed, cursor speed). On a straight piece from (v1, Y1) with slope m,
steepness is m·v / (Y1 + m(v − v1)): it starts high right after each bend and falls toward 1.
For a chord of a v² curve spanning a speed ratio r, it starts at 1 + r and ends at 1 + 1/r. So a
4-point curve that matches the Mac's gain over 3–400 mm/s has a sawtooth steepness, with spikes
of about 4 just after the bends. Near a spike, a small change in finger speed makes the cursor
shoot ahead. Users feel this as jumpiness. The first version of this tool matched the gain within
10%, but it had a steepness spike of 4.1 at 100 mm/s, right where fast circles and medium moves
happen.

**Objective.** Each point's X and Y move multiplicatively (coordinate descent, coarse to fine),
from 25 random starts on the Mac curve (fixed seed), to minimise

    RMS(log gain − log target) + w · RMS(max(steepness − Mac steepness, 0))

The gain term covers 3–400 mm/s (log-spaced). The steepness term covers 10–300 mm/s, and
w = `--smooth` (default 0.5). Only steepness *above* the Mac's is penalised: flatter spots feel
calm, steeper spots feel jumpy.

Trade-off on the test device (Surface Pro 11, Mac target at tracking speed 2.5):

| `--smooth` | gain RMS difference | steepest spot (Mac: 2.0) | notes |
|---|---|---|---|
| 0 | 10% | 3.6 | closest average match |
| 0.5 (default) | 13–16% | 3.2–3.3 | flicks above 300 mm/s about 20–35% short |
| 1 | 28% | 2.5 | fast moves clearly slower than the Mac |

No 4-point curve can match both the Mac's gain and its smoothness. 0.5 was chosen by feel on the
test device.

## 6. Results on the test device

Surface Pro 11, matched to a 16" MacBook Pro at tracking speed 2.5, by screen fraction. Measured
after applying the curve (gain = screen mm per finger mm):

| finger speed (mm/s) | Mac target | before | after |
|---|---|---|---|
| 12 | 0.92 | 1.21 | 1.10 |
| 30 | 1.56 | 2.76 | 1.81 |
| 50 | 2.28 | 3.26 | 2.19 |
| 80 | 3.36 | 3.91 | 3.10 |
| 120 | 4.82 | 4.44 | 5.00 |
| 200 | 7.80 | 6.74 | 8.82 |
| 300 | 11.6 | 7.80 | 9.27 |

"Before" was a lightly tuned curve (the slowest gain lowered to 1.0). "After" is the first
version of the design (no steepness term). It matched the gain well but felt jumpier than the Mac,
which led to the steepness term above. The test device now uses a `--smooth 0.5` curve.

Other findings:

- Touchpad firmware ignores movements under about 0.5 mm (Microsoft's certification limit for
  stationary jitter). A lower gain at slow speed made tiny movements register better, presumably
  because the finger travels further for the same cursor distance.
- At 60 Hz, fast cursor movement looked jumpy because the cursor moves tens of mm between frames.
  At 120 Hz it was smooth. This is a display effect, not the curve. The display was later found
  back at 60 Hz (reported by `Win32_VideoController.CurrentRefreshRate`), so check it again if
  things feel jumpy. "Dynamic" refresh rate may stay at 60 Hz for normal cursor movement.
- In about 20% of touchpad reports the logged cursor position did not change, even at speeds
  where it should move tens of pixels. The next report did not show a matching catch-up. This may
  be an artefact of reading `GetCursorPos` while handling `WM_INPUT`, so it is not used anywhere.
  Open question.

## Limits and open questions

- Tested on one device (Surface Pro 11, Windows 11 on ARM). Other precision touchpads should work
  the same way, but drivers differ.
- The curve is shared with the mouse when "Enhance pointer precision" is on.
- The model assumes `HonorMouseAccelSetting` = 0 and "Enhance pointer precision" on.
- The fit is valid only at the touchpad cursor speed used while recording.
- macOS also gives the first event after a pause near-minimum gain; this is not modelled.

## Command-line use

    .\Record-Touchpad.ps1 [-Seconds 40] [-OutDir .\recordings]
    uv run Fit-MacCurve.py recordings\*.csv --mac-scaling 2.5 --mac-model mbp16 --match screen --out recordings\latest-fit.json
    .\Set-TouchpadCurve.ps1 -FromFit recordings\latest-fit.json
    .\Set-TouchpadCurve.ps1                 # show the current curve
    .\Set-TouchpadCurve.ps1 -Restore        # Windows default
    .\Set-TouchpadCurve.ps1 -RestoreBackup  # your original settings

`uv run Fit-MacCurve.py --help` lists all options. If a recording has no screen width (no raw DPI
from the display), pass `--screen-width-mm`.

# mac-feel-touchpad

Make the touchpad on your Windows laptop feel like a MacBook trackpad.

![Chart: the MacBook curve (black), a Windows laptop before (gray) and after (red)](docs/example-fit.png)

## Why this exists

If you use a MacBook and a Windows laptop, you probably know the feeling. The Mac trackpad feels
right. Small, slow movements are precise. A quick flick sends the cursor across the screen. Then you
switch to Windows, and the touchpad feels wrong. The cursor is jumpy at medium speed, and fast
flicks stop short. Your hand has to relearn every time you switch.

This happened to me every day. Windows does not let you change how its touchpad accelerates,
and no tool I found could copy the Mac's feel. So I measured both and built one.

The difference is not the hardware. It is **acceleration**: how much faster the cursor moves when
your finger moves faster. Both systems use acceleration, but with very different curves. The Mac's
curve rises smoothly, about 20 times from a slow crawl to a fast flick. Windows' default curve
rises only about 4–5 times, and in a few sudden steps.

## What this tool does

1. It **records** your touchpad for 40 seconds while you move your finger. It sees exactly how far
   your finger moved (in millimetres) and how far the cursor moved on screen.
2. It **works out** how Windows turns finger movement into cursor movement on *your* laptop.
3. It **calculates** a new Windows acceleration curve that copies the Mac. It uses Apple's own
   published formula and curve data, at the tracking speed you use on your Mac.
4. It **applies** the new curve. Undo is one click away.

It does not install a driver. It does not run in the background. It does not need administrator
rights. It changes one standard Windows setting (the pointer acceleration curve), and it saves your
original setting first so you can always go back.

## Will it work on my laptop?

You need:

- **Windows 10 or 11** with a **precision touchpad**. Most laptops from the last several years have
  one. To check: open Settings → Bluetooth & devices → Touchpad. If it says "Your PC has a
  precision touchpad", you are fine. (The tool's "Check" step tests this too.)
- **About 10 minutes.**
- **Internet**, the first time only. The calculation step uses a small, free tool called
  [uv](https://docs.astral.sh/uv/) to download what it needs. The menu can install uv for you.
- Optional: your Mac nearby, to look up its tracking speed. If you don't have it, the tool uses the
  macOS default.

It was developed and tested on a Microsoft Surface Pro 11 (Windows on ARM). It is written to work
on any Windows laptop with a precision touchpad, but other laptops have not been tested yet.
Please open an issue to say how it went on yours.

## Two Windows settings this relies on

Windows has one acceleration curve, stored in the registry. The tool changes that curve. Two other
settings decide whether your touchpad actually uses it. Both are on the right value by default, and
the menu's **Check** step tests them, but it helps to know what they are.

**1. "Enhance pointer precision"** (Control Panel → Mouse → Pointer Options). This is Windows'
name for pointer acceleration. When it is on, Windows uses the acceleration curve. It is on by
default. Leave it on. (The tool turns it on when it applies a curve.)

**2. "Honor mouse acceleration setting"** (`HonorMouseAccelSetting`). This is a hidden touchpad
setting with no switch in Settings. It decides whether the touchpad follows setting 1:

- **0 (the default):** the touchpad *always* uses acceleration, whatever setting 1 says. So the
  touchpad always uses the curve. This is what the tool expects.
- **1:** the touchpad follows setting 1. Some online guides tell people to set this to 1 and turn
  off "Enhance pointer precision" to remove touchpad acceleration. If you did that, the touchpad
  ignores the curve, and this tool has no effect.

Many guides also say Windows touchpads ignore the mouse acceleration curve completely. That is not
what we found: with the default value 0, the touchpad clearly follows the curve. (A test with an
extreme curve made the cursor dramatically faster.)

### Quick test: does your touchpad follow the curve?

This takes about two minutes. It sets a deliberately extreme curve, so you can feel whether the
touchpad uses it, and then puts everything back.

1. Open the `mac-feel-touchpad` folder in File Explorer. Click the address bar, type `powershell`,
   and press Enter. A PowerShell window opens in that folder.
2. Paste this and press Enter:

   ```
   powershell -ExecutionPolicy Bypass -File .\Set-TouchpadCurve.ps1 -Gain 10,10,10,10
   ```

   (Your current settings are saved to `backup-original.txt` first, if this is your first change.)
3. Sign out of Windows and sign back in.
4. Move your finger on the touchpad. **If the cursor is now much faster, especially on small, slow
   movements, your touchpad follows the curve** and this tool will work. If nothing changed, run
   Check in the menu: `HonorMouseAccelSetting` is probably 1.

**Roll back** (do this right after the test):

1. Open PowerShell in the folder again (step 1 above). The fast cursor is still usable; if it is
   too hard, press the Windows key, type `powershell`, and press Enter, then type
   `cd ` followed by the folder path.
2. Paste this and press Enter:

   ```
   powershell -ExecutionPolicy Bypass -File .\Set-TouchpadCurve.ps1 -RestoreBackup
   ```

   This puts back exactly what you had before you first used the tool. If you had already applied
   a Mac-like curve and want that back instead, use
   `-FromFit recordings\latest-fit.json` instead of `-RestoreBackup`.
3. Sign out and sign back in. You can sign out without the touchpad: press **Ctrl+Alt+Delete**,
   then choose **Sign out** with the arrow keys and Enter.

If Check says this setting is 1, set it back to 0, then sign out and back in:

```
.\Set-TouchpadCurve.ps1 -HonorMouseAccel 0
```

## How to use it

### 1. Download

Click the green **Code** button on this page, then **Download ZIP**. Unzip it somewhere you will
keep, for example `Documents\mac-feel-touchpad`. (Keep the folder: your original settings are
saved inside it.)

### 2. Start the menu

Double-click **`Start-MacFeel.cmd`**. A window with a menu opens.

If Windows shows a blue "Windows protected your PC" box, click **More info**, then **Run anyway**.
This appears for any file downloaded from the internet. You can read every script in this folder
first; they are plain text.

### 3. Check (menu option 1)

This checks that you have a precision touchpad and that uv is installed. If uv is missing, type
`Y` to install it. Then run Check again.

It also shows your **touchpad cursor speed** (Settings → Bluetooth & devices → Touchpad → Cursor
speed). Set it to what you like now, and **keep it there**. The new curve is calculated for this
speed. If you change it later, record and calculate again.

### 4. Record (menu option 2), twice

A small window counts down 40 seconds. During that time:

- Use **one finger only**.
- Make many **short strokes** in all directions, and **lift your finger** between strokes.
- **Mix speeds**: very slow crawls, medium moves, and fast flicks.

The cursor jumps back to the middle of the screen each time you lift your finger. That is on
purpose: it keeps fast strokes from hitting the edge of the screen.

Do this **twice**. Two recordings give a more reliable result.

### 5. Calculate (menu option 3)

The menu asks three questions:

- **Which Mac** to copy (MacBook Pro 16" or 14", MacBook Air 13" or 15", or other). This matters
  because screen size affects how far the cursor should move.
- **The Mac's tracking speed.** On the Mac: System Settings → Trackpad → Tracking speed. Count the
  slider position from the left, 1 (slowest) to 10 (fastest). The macOS default is 4. Or, for the
  exact value, open Terminal on the Mac and run `defaults read -g com.apple.trackpad.scaling`
  (if it says "does not exist", you are on the default).
- **How to match distances.** Choose **1 (same share of the screen)** unless you have a reason not
  to. Your laptop screen is probably a different size from the Mac's. With option 1, a flick that
  crosses half the Mac's screen also crosses half of yours. With option 2 the cursor moves the same
  number of millimetres, which tends to overshoot on a smaller screen.

The first time, this step downloads a few things and can take a minute. Then a **chart** opens:

- **Black line**: the Mac.
- **Dots**: your touchpad as recorded.
- **Gray dashed line**: your touchpad now.
- **Red line**: your touchpad with the new curve.

The closer red is to black, the better. The window also prints the expected difference, usually
10–15%. The red line does not hug the black one exactly on purpose: the tool gives up a little
accuracy to avoid jumpy spots (see "Tips" below).

### 6. Apply (menu option 4)

Type `Y` to apply. Then **sign out of Windows and sign back in**. The new curve only starts working
after you sign in again. The menu can sign you out for you (save your work first).

### 7. Try it

Use it for a while. If you want to check the result, record again and calculate again: the chart
then shows how close your touchpad really is to the Mac now.

## How to undo

Start the menu and choose **5) Undo**:

- **1** puts back the Windows default curve.
- **2** puts back exactly what you had before you first used this tool.

Then sign out and back in.

## Tips and good to know

- **Fast movements look jumpy?** Check your screen's refresh rate (Settings → Display → Advanced
  display). At 60 Hz, a fast-moving cursor skips across the screen in big steps, even with a
  perfect curve. MacBooks with ProMotion run at 120 Hz. If your laptop supports 120 Hz, choose
  **120 Hz**, not "Dynamic": Dynamic can stay at 60 Hz while you move the cursor. It uses a bit
  more battery. Check again now and then; Windows can switch it back.
- **Why not copy the Mac exactly?** Windows only allows a curve made of 4 straight pieces. The
  Mac's curve is smooth. A straight-piece curve that copies the Mac's speeds as closely as possible
  gets steep just after each bend. There, a small change in finger speed makes the cursor shoot
  ahead, which feels jumpy. So the tool accepts a slightly bigger difference (10–15% instead of
  about 10%) to keep those steep spots smaller. Technical readers can change this with `--smooth`
  (see [TECHNICAL.md](TECHNICAL.md)).
- **It also affects an external mouse.** Windows uses one acceleration curve for both the touchpad
  and the mouse (when "Enhance pointer precision" is on, which is the default). Keep "Enhance
  pointer precision" on: the tool needs it. If you use a mouse a lot and dislike the change, this
  tool may not suit you, or you can undo it while you use the mouse.
- **Changed the touchpad cursor speed?** Delete the recordings (menu option 6), then record,
  calculate and apply again.
- **It will not be 100% identical.** Expect 10–15% difference on average. Very fast flicks will
  feel shorter than on the Mac (about 20–30%).
- **Tiny movements.** Most touchpads ignore finger movements smaller than about half a millimetre
  (to filter out noise). A Mac-like curve, which is gentle at slow speeds, usually makes small
  precise movements easier, not harder.

## Questions

**Is it safe?** It changes two values in your user settings (registry, under
`HKEY_CURRENT_USER\Control Panel\Mouse`): the pointer acceleration curve. These are the same values
Windows itself uses. Nothing is installed, nothing runs in the background, and undo puts back your
saved original.

**Does it send my data anywhere?** No. Recordings stay in the `recordings` folder and only contain
finger and cursor positions. The only internet use is uv downloading Python packages for the
calculation.

**Why do I need to record? Can't you just give me the numbers?** Every laptop is different: the
touchpad size, how its driver reports movement, the screen size and resolution, and your cursor
speed setting. A curve calculated on one laptop would feel wrong on another. The recording measures
your laptop so the curve fits it.

**I don't have a Mac. Can I still use it?** Yes. Choose the Mac model you are used to (or just
MacBook Pro 16"), and keep the default tracking speed.

**Does it work with external touchpads, like the Apple Magic Trackpad on Windows?** If Windows sees
it as a precision touchpad, it should, but this has not been tested.

## Troubleshooting

- **"No touchpad movement was received"**: you did not touch the touchpad during the recording,
  or your laptop does not have a precision touchpad.
- **"Not enough usable movement"**: record again. Keep moving for most of the 40 seconds, with
  one finger, and include slow and fast strokes.
- **"uv is not installed"**: run Check (menu option 1) and type `Y` to install it. If it still
  fails, close the window and start `Start-MacFeel.cmd` again.
- **Nothing changed after Apply**: you need to sign out and sign back in. If it still feels the
  same, run Check: the hidden setting `HonorMouseAccelSetting` may be 1 (see "Two Windows settings
  this relies on").
- **The chart's red line is far from black**: record twice more (delete old recordings first if you
  changed the cursor speed) and calculate again.

## For technical readers

See [TECHNICAL.md](TECHNICAL.md) for how it works: the Windows curve format, how the touchpad is
read, the model and the fitting, Apple's acceleration formula, results and limits.

## Credits

- The Mac trackpad curve data comes from
  [omarchy-trackpad-plus](https://github.com/davefano/omarchy-trackpad-plus) (MIT license), which
  exported it from a MacBook Pro (M1 Pro).
- The Mac acceleration formula is from Apple's open-source
  [IOHIDFamily](https://github.com/apple-oss-distributions/IOHIDFamily).
- See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).

## License

MIT. See [LICENSE](LICENSE).

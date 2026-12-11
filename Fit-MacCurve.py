# /// script
# requires-python = ">=3.11"
# dependencies = ["polars", "numpy", "matplotlib"]
# ///
"""Fit a Windows pointer curve so a Windows touchpad feels like a MacBook trackpad.

Usage (from this folder):
    uv run Fit-MacCurve.py recordings/*.csv --mac-scaling 2.5 --mac-model mbp16 --out recordings/latest-fit.json

What it does:
1. Reads recordings made by Record-Touchpad.ps1 (finger position in mm + cursor position in pixels).
2. Measures your touchpad's gain: how far the cursor moves on screen per mm of finger movement,
   at each finger speed.
3. Fits a model of Windows' curve: gain(v) = b * Y(a*v) / (a*v), where Y is the SmoothMouse curve
   that was active while recording. a and b are scale factors unique to your laptop.
4. Computes the MacBook's gain at the given tracking speed (Apple's own formula and curve data).
5. Picks 4 new curve points so your laptop matches the Mac as closely as possible, prints a table,
   saves a plot, and (with --out) saves the result for Set-TouchpadCurve.ps1 -FromFit.

See TECHNICAL.md for the details.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import math
import sys
from pathlib import Path

import numpy as np
import polars as pl

# --- macOS side -------------------------------------------------------------------
# HIDAccelCurves of the MacBook Pro M1 Pro built-in trackpad (MacBookPro18,3, macOS 15.7.9),
# from github.com/davefano/omarchy-trackpad-plus, tools/macos/profiles/MacBookPro18-3.json (MIT).
# Columns: index (= tracking speed), linear, parabolic, cubic, tangent_linear, tangent_root, all 16.16 fixed point.
MAC_CURVES = [
    (0, 65536, 0, 0, 484966, 1376256),
    (8192, 64881, 32768, 5243, 478413, 1310720),
    (32768, 64225, 43254, 6554, 471859, 1245184),
    (45056, 62915, 54395, 7864, 465306, 1179648),
    (57344, 61604, 65536, 9830, 458752, 1114112),
    (65536, 60293, 75366, 11796, 458752, 1048576),
    (98304, 58327, 85197, 13763, 458752, 983040),
    (131072, 56361, 95027, 15729, 458752, 917504),
    (163840, 54395, 108790, 18350, 458752, 851968),
    (196608, 65536, 123208, 23593, 458752, 786432),
]
MAC_EVENT_HZ = 123.4      # trackpad event rate measured on the M1 Pro (same profile)
MAC_FRAME_RATE = 67.0     # IOHIDFamily FRAME_RATE
MAC_CPI = 400.0           # HIDPointerResolution, counts per inch
MAC_CURSOR_SCALE = 96.0 / 67.0  # IOHIDFamily kCursorScale

# Mac screen presets: (description, screen width in mm, default "looks like" width in points).
MAC_MODELS = {
    "mbp16": ("MacBook Pro 16-inch (2021 or later)", 345.6, 1728),
    "mbp14": ("MacBook Pro 14-inch (2021 or later)", 301.2, 1512),
    "mba13": ("MacBook Air 13-inch (2022 or later)", 290.3, 1470),
    "mba15": ("MacBook Air 15-inch (2023 or later)", 326.6, 1440),
}


def mac_curve(scaling: float) -> dict:
    """Interpolate curve parameters exactly as IOHIDParametricAcceleration::CreateWithParameters."""
    rows = [tuple(v / 65536 for v in r) for r in MAC_CURVES]
    cur = 0
    for i, r in enumerate(rows):
        if scaling >= r[0]:
            cur = i
    p = list(rows[cur])
    if rows[cur][0] < scaling and cur + 1 < len(rows):
        lo, hi = rows[cur], rows[cur + 1]
        ratio = (scaling - lo[0]) / (hi[0] - lo[0])
        p = [l + ratio * (h - l) for l, h in zip(lo, hi)]
    _, L, P, C, t0, t1 = p
    y0 = L * t0 + (P * t0) ** 2 + (C * t0) ** 3
    m0 = L + 2 * t0 * P**2 + 3 * t0**2 * C**3
    b0 = y0 - m0 * t0
    y1 = m0 * t1 + b0
    m1 = 2 * y1 * m0
    b1 = y1**2 - m1 * t1
    return dict(L=L, P=P, C=C, t0=t0, t1=t1, m0=m0, b0=b0, m1=m1, b1=b1)


def mac_f(c: dict, x: np.ndarray) -> np.ndarray:
    x = np.asarray(x, dtype=float)
    seg1 = c["L"] * x + (c["P"] * x) ** 2 + (c["C"] * x) ** 3
    seg2 = c["m0"] * x + c["b0"]
    seg3 = np.sqrt(np.maximum(c["m1"] * x + c["b1"], 0))
    return np.where(x <= c["t0"], seg1, np.where(x <= c["t1"], seg2, seg3))


def mac_gain(v_mm_s, scaling: float, pt_per_mm: float) -> np.ndarray:
    """Screen mm per finger mm on the Mac at finger speed v (mm/s)."""
    c = mac_curve(scaling)
    counts_per_event = np.asarray(v_mm_s, dtype=float) / 25.4 * MAC_CPI / MAC_EVENT_HZ
    x = counts_per_event * MAC_FRAME_RATE / MAC_CPI
    points_per_count = mac_f(c, x) * MAC_CURSOR_SCALE / counts_per_event
    return points_per_count * MAC_CPI / 25.4 / pt_per_mm


# --- Windows side -----------------------------------------------------------------
def parse_curve(hexstr: str) -> np.ndarray:
    b = bytes(int(h, 16) for h in hexstr.split())
    return np.array([int.from_bytes(b[i:i + 8], "little", signed=True) / 65536 for i in range(0, 40, 8)])


def win_shape(s, X: np.ndarray, Y: np.ndarray) -> np.ndarray:
    """Y(s)/s for the piecewise-linear SmoothMouse curve, extending the last segment."""
    s = np.asarray(s, dtype=float)
    y = np.interp(s, X, Y)
    slope = (Y[-1] - Y[-2]) / (X[-1] - X[-2])
    y = np.where(s > X[-1], Y[-1] + slope * (s - X[-1]), y)
    return y / s


def load_log(csv: Path) -> tuple[pl.DataFrame, list[float], dict]:
    meta = json.loads(csv.with_suffix(".json").read_text(encoding="utf-8-sig"))
    lines = csv.read_text(encoding="utf-8").splitlines()
    lifts = [float(l.split(",")[1]) for l in lines if l.startswith("#lift")]
    df = pl.read_csv(csv, comment_prefix="#")
    return df, lifts, meta


def screen_mm_per_px(meta: dict, override_mm: float | None) -> float:
    width_mm = override_mm or meta.get("screen_width_mm")
    if not width_mm:
        sys.exit("The recording does not say how wide your screen is. Run again with --screen-width-mm <mm>.")
    return float(width_mm) / meta["screen_w_px"]


def windows_from_log(df: pl.DataFrame, lifts: list[float], meta: dict, mm_per_px: float):
    W, H = meta["screen_w_px"], meta["screen_h_px"]
    d = df.filter((pl.col("slot") == 0) & (pl.col("contact_count") == 1)).sort("t_ms")
    if d.height < 50:
        return pl.DataFrame(schema={"v": pl.Float64, "gain": pl.Float64}), 0, float("nan")
    t, x, y = d["t_ms"].to_numpy(), d["x_mm"].to_numpy(), d["y_mm"].to_numpy()
    cx, cy, cid = d["cur_x"].to_numpy(), d["cur_y"].to_numpy(), d["contact_id"].to_numpy()

    # Split into strokes: time gap, contact id change, or a lift in between.
    lifts_arr = np.array(sorted(lifts))
    new = np.zeros(len(t), dtype=bool)
    new[0] = True
    lift_between = np.searchsorted(lifts_arr, t[1:]) != np.searchsorted(lifts_arr, t[:-1])
    new[1:] = (np.diff(t) > 40) | (np.diff(cid) != 0) | lift_between
    stroke = np.cumsum(new)

    # Cursor lag (in reports): pick the shift that best correlates finger and cursor steps.
    best_lag, best_r = 0, -2.0
    for lag in range(0, 4):
        fs, cs = [], []
        for s in np.unique(stroke):
            idx = np.where(stroke == s)[0]
            if len(idx) < lag + 3:
                continue
            f = np.hypot(np.diff(x[idx]), np.diff(y[idx]))
            c = np.hypot(np.diff(cx[idx]), np.diff(cy[idx]))
            fs.append(f[: len(f) - lag] if lag else f)
            cs.append(c[lag:])
        if fs:
            r = np.corrcoef(np.concatenate(fs), np.concatenate(cs))[0, 1]
            if r > best_r:
                best_lag, best_r = lag, r

    rows = []
    for s in np.unique(stroke):
        idx = np.where(stroke == s)[0]
        if len(idx) < 6:
            continue
        t0, n, i = t[idx[0]], len(idx), 0
        while i < n - 1 - best_lag:
            a, j = idx[i], i + 1
            # Grow the window until the finger moved >= 0.8 mm or 120 ms passed.
            while j < n - 1 - best_lag:
                bj = idx[j]
                if math.hypot(x[bj] - x[a], y[bj] - y[a]) >= 0.8 or t[bj] - t[a] >= 120:
                    break
                j += 1
            b = idx[j]
            dt_s = (t[b] - t[a]) / 1000
            dfm = math.hypot(x[b] - x[a], y[b] - y[a])
            ca, cb = idx[i + best_lag], idx[j + best_lag]
            win = idx[i + best_lag: j + best_lag + 1]
            near_edge = (cx[win].min() <= 2 or cx[win].max() >= W - 3 or cy[win].min() <= 2 or cy[win].max() >= H - 3)
            if dt_s > 0 and dfm >= 0.3 and t[a] - t0 >= 60 and not near_edge:
                dcm = math.hypot(cx[cb] - cx[ca], cy[cb] - cy[ca]) * mm_per_px
                rows.append((dfm / dt_s, dcm / dfm))
            i = j
    return pl.DataFrame(rows, schema=["v", "gain"], orient="row"), best_lag, best_r


def bin_gain(w: pl.DataFrame) -> pl.DataFrame:
    edges = np.geomspace(1, 1500, 25)
    v, g = w["v"].to_numpy(), w["gain"].to_numpy()
    out = []
    for lo, hi in zip(edges[:-1], edges[1:]):
        m = (v >= lo) & (v < hi) & (g > 0)
        if m.sum() >= 5:
            out.append((math.sqrt(lo * hi), float(np.median(g[m])), int(m.sum()),
                        float(np.percentile(g[m], 25)), float(np.percentile(g[m], 75))))
    return pl.DataFrame(out, schema=["v", "gain", "n", "q25", "q75"], orient="row")


def fit_ab(bins) -> tuple[float, float, float]:
    best = (None, None, 1e9)
    for a in np.geomspace(1e-4, 10, 4000):
        res_all, w_all = [], []
        for bd, X, Y in bins:
            v, g, n = bd["v"].to_numpy(), bd["gain"].to_numpy(), bd["n"].to_numpy()
            res_all.append(np.log(g) - np.log(win_shape(a * v, X, Y)))
            w_all.append(np.sqrt(n))
        r, w = np.concatenate(res_all), np.concatenate(w_all)
        logb = np.sum(w * r) / np.sum(w)
        err = math.sqrt(np.sum(w * (r - logb) ** 2) / np.sum(w))
        if err < best[2]:
            best = (a, math.exp(logb), err)
    return best


def steepness(gain: np.ndarray, vs: np.ndarray) -> np.ndarray:
    """d log(cursor speed) / d log(finger speed). The Mac stays near 2 at every speed.

    Windows' curve is 4 straight pieces, so its steepness jumps at each bend. Where it is much
    higher than the Mac's, a small change in finger speed makes the cursor shoot ahead (feels jumpy).
    """
    return np.gradient(np.log(gain * vs), np.log(vs))


def design(a: float, b: float, target, vlo: float, vhi: float, smooth: float, restarts: int = 25):
    """Choose 4 curve points so the predicted gain matches the Mac target without steep spots.

    Minimises RMS(log gain error) + smooth * RMS(steepness above the Mac's), over vlo-vhi mm/s
    (steepness only over 10-300 mm/s, where most movement happens). Random restarts with a fixed
    seed, then multiplicative coordinate descent on each point's X and Y.
    """
    vs = np.geomspace(vlo, vhi, 300)
    tgt = target(vs)
    tgt_steep = steepness(tgt, vs)
    band = (vs >= max(vlo, 10)) & (vs <= min(vhi, 300))

    def err_xy(X, Y):
        if np.any(np.diff(X) <= 0) or np.any(np.diff(Y) <= 0):
            return 1e9
        pred = b * win_shape(a * vs, X, Y)
        e = float(np.sqrt(np.mean((np.log(pred) - np.log(tgt)) ** 2)))
        if smooth > 0:
            excess = np.maximum(steepness(pred, vs) - tgt_steep, 0)[band]
            e += smooth * float(np.sqrt(np.mean(excess ** 2)))
        return e

    def refine(X, Y):
        for step in (np.geomspace(0.6, 1.6, 31), np.geomspace(0.9, 1.1, 21), np.geomspace(0.98, 1.02, 11)):
            for _ in range(6):
                for k in range(1, 5):
                    for arr in ("Y", "X"):
                        base = (X if arr == "X" else Y).copy()
                        best_f, best_e = 1.0, err_xy(X, Y)
                        for fct in step:
                            trial = base.copy()
                            trial[k] *= fct
                            e = err_xy(trial, Y) if arr == "X" else err_xy(X, trial)
                            if e < best_e:
                                best_f, best_e = fct, e
                        (X if arr == "X" else Y)[k] *= best_f
        return X, Y

    rng = np.random.default_rng(1)
    best = None
    for _ in range(restarts):
        # Start with the 4 points on the Mac curve at random finger speeds, then refine.
        v = np.sort(np.exp(rng.uniform(np.log(vlo * 1.3), np.log(vhi * 1.1), 4)))
        if np.any(np.diff(np.log(v)) < 0.3):
            continue
        X = np.concatenate([[0], a * v])
        Y = np.concatenate([[0], target(v) * a * v / b * rng.uniform(0.85, 1.15, 4)])
        X, Y = refine(X, Y)
        e = err_xy(X, Y)
        if best is None or e < best[0]:
            best = (e, X.copy(), Y.copy())
    _, X, Y = best
    pred = b * win_shape(a * vs, X, Y)
    rms = float(np.sqrt(np.mean((np.log(pred) - np.log(tgt)) ** 2)))
    return X, Y, rms, float(steepness(pred, vs)[band].max()), float(tgt_steep[band].max())


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("logs", nargs="+", type=Path, help="recordings (.csv) from Record-Touchpad.ps1")
    ap.add_argument("--mac-scaling", type=float, default=0.6875,
                    help="Mac tracking speed (com.apple.trackpad.scaling). macOS default: 0.6875")
    ap.add_argument("--mac-model", choices=sorted(MAC_MODELS), default="mbp16", help="which Mac screen to match")
    ap.add_argument("--mac-screen-mm", type=float, help="override: Mac screen width in mm")
    ap.add_argument("--mac-points-wide", type=float, help="override: Mac display 'looks like' width in points")
    ap.add_argument("--screen-width-mm", type=float, help="override: width of this laptop's screen in mm")
    ap.add_argument("--match", choices=["screen", "mm"], default="screen",
                    help="screen: same fraction of the screen width as on the Mac (recommended); "
                         "mm: same physical cursor distance as on the Mac")
    ap.add_argument("--vmin", type=float, default=3, help="slowest finger speed to match (mm/s)")
    ap.add_argument("--vmax", type=float, default=400, help="fastest finger speed to match (mm/s)")
    ap.add_argument("--smooth", type=float, default=0.5,
                    help="how much to avoid steep (jumpy) spots, at some cost in accuracy. "
                         "0 = closest average match, 0.5 = default, 1 = smoother still")
    ap.add_argument("--out", type=Path, help="save the result as JSON (for Set-TouchpadCurve.ps1 -FromFit)")
    args = ap.parse_args()

    name, mac_mm, mac_pts = MAC_MODELS[args.mac_model]
    mac_mm = args.mac_screen_mm or mac_mm
    mac_pts = args.mac_points_wide or mac_pts
    mac_pt_per_mm = mac_pts / mac_mm

    fits, cursor_speeds, local_width_mm, total_windows = [], set(), None, 0
    for log in args.logs:
        df, lifts, meta = load_log(log)
        mm_px = screen_mm_per_px(meta, args.screen_width_mm)
        local_width_mm = mm_px * meta["screen_w_px"]
        w, lag, r = windows_from_log(df, lifts, meta, mm_px)
        bd = bin_gain(w)
        X, Y = parse_curve(meta["SmoothMouseXCurve"]), parse_curve(meta["SmoothMouseYCurve"])
        cursor_speeds.add(meta["CursorSpeed"])
        total_windows += len(w)
        print(f"{log.name}: {len(w)} usable samples, CursorSpeed {meta['CursorSpeed']}, "
              f"screen {local_width_mm:.0f} mm wide")
        if meta.get("HonorMouseAccelSetting") == 1:
            print("  WARNING: HonorMouseAccelSetting was 1 during this recording; the model assumes 0.")
        if bd.height:
            fits.append((bd, X, Y, log))

    if not fits or total_windows < 200:
        sys.exit("Not enough usable movement in the recordings. Record again (twice), using one finger, "
                 "with many short strokes from very slow to very fast.")
    if len(cursor_speeds) > 1:
        print("WARNING: the recordings used different touchpad cursor speeds. Use one speed for all recordings.")

    a, b, err = fit_ab([(bd, X, Y) for bd, X, Y, _ in fits])
    model_err_pct = 100 * (math.exp(err) - 1)
    print(f"\nModel of this laptop: a = {a:.5g}, b = {b:.4g}, fit error {model_err_pct:.1f}%")
    if err > 0.15:
        print("WARNING: the model fits poorly. Record again with steadier, straighter strokes.")

    all_v = np.concatenate([bd["v"].to_numpy() for bd, *_ in fits])
    if all_v.max() < 200:
        print("NOTE: few fast strokes were recorded; the fast end of the curve is a guess. Add some fast flicks.")
    if all_v.min() > 15:
        print("NOTE: few slow strokes were recorded; the slow end of the curve is a guess. Add some slow crawls.")

    scale = local_width_mm / mac_mm if args.match == "screen" else 1.0
    target = lambda v: scale * mac_gain(v, args.mac_scaling, mac_pt_per_mm)  # noqa: E731
    print("\nDesigning the new curve (takes a minute)...")
    Xn, Yn, derr, steep_new, steep_mac = design(a, b, target, args.vmin, args.vmax, args.smooth)
    mismatch_pct = 100 * (math.exp(derr) - 1)

    print(f"\nTarget: {name}, tracking speed {args.mac_scaling}, matched by "
          f"{'fraction of screen width (x %.3f)' % scale if args.match == 'screen' else 'physical distance'}")
    print(f"Predicted difference from the Mac: about {mismatch_pct:.0f}% on average "
          f"({args.vmin:g}-{args.vmax:g} mm/s finger speed)")
    print(f"Steepest spot: {steep_new:.1f} (Mac: {steep_mac:.1f}; higher feels jumpier; --smooth {args.smooth:g})\n")
    print(" finger speed   Mac      now (measured)   new curve (predicted)")
    bd0, X0, Y0, _ = fits[-1]
    meas = {float(v): (float(g), int(n)) for v, g, n in zip(bd0["v"], bd0["gain"], bd0["n"])}
    for v in [3, 5, 8, 12, 20, 30, 50, 80, 120, 200, 300, 400]:
        mt = float(target(np.array([v]))[0])
        new = float(b * win_shape(np.array([a * v]), Xn, Yn)[0])
        near = min(meas, key=lambda k: abs(math.log(k / v))) if meas else None
        ms = f"{meas[near][0]:6.2f}" if near and abs(math.log(near / v)) < 0.25 else "     -"
        print(f"  {v:5d} mm/s   {mt:6.2f}   {ms}           {new:6.2f}")
    print("  (gain = screen mm the cursor moves per mm your finger moves)")

    xs = ",".join(f"{x:.4f}" for x in Xn[1:])
    ys = ",".join(f"{y:.4f}" for y in Yn[1:])
    speed = sorted(cursor_speeds)[0]
    print(f"\nKeep the touchpad cursor speed at {speed} (the result depends on it). To apply:")
    print(f"  .\\Set-TouchpadCurve.ps1 -XPoints {xs} -YPoints {ys}")
    print("then sign out and back in.")

    if args.out:
        result = {
            "created": dt.datetime.now().isoformat(timespec="seconds"),
            "x_points": [round(float(x), 4) for x in Xn[1:]],
            "y_points": [round(float(y), 4) for y in Yn[1:]],
            "cursor_speed": speed,
            "mac_model": args.mac_model,
            "mac_scaling": args.mac_scaling,
            "match": args.match,
            "smooth": args.smooth,
            "predicted_difference_pct": round(mismatch_pct, 1),
            "max_steepness": round(steep_new, 2),
            "model_fit_error_pct": round(model_err_pct, 1),
            "recordings": [p.name for p in args.logs],
        }
        args.out.write_text(json.dumps(result, indent=2), encoding="utf-8")
        print(f"\nSaved: {args.out}")

    try:
        import matplotlib
        matplotlib.use("Agg")
        import matplotlib.pyplot as plt
        vs = np.geomspace(2, 800, 300)
        fig, ax = plt.subplots(figsize=(8, 5))
        ax.plot(vs, target(vs), color="black", lw=2, label=f"Mac target ({name}, tracking {args.mac_scaling})")
        for i, (bd, X, Y, log) in enumerate(fits):
            ax.errorbar(bd["v"], bd["gain"], yerr=[bd["gain"] - bd["q25"], bd["q75"] - bd["gain"]],
                        fmt="o", ms=4, alpha=0.6, label="this laptop, measured" if i == 0 else None)
        ax.plot(vs, b * win_shape(a * vs, X0, Y0), lw=1, ls="--", color="gray", label="this laptop now (model)")
        ax.plot(vs, b * win_shape(a * vs, Xn, Yn), color="tab:red", lw=2, label="this laptop with new curve")
        ax.set_xscale("log")
        ax.set_yscale("log")
        ax.set_xlabel("finger speed (mm per second)")
        ax.set_ylabel("cursor distance per finger distance")
        ax.set_title("Touchpad acceleration: Mac vs this laptop")
        ax.grid(True, which="both", alpha=0.3)
        ax.legend(fontsize=8)
        png = (args.out.with_suffix(".png") if args.out else args.logs[-1].with_name(args.logs[-1].stem + "-fit.png"))
        fig.tight_layout()
        fig.savefig(png, dpi=130)
        print(f"Plot:  {png}")
    except Exception as e:  # plotting is optional
        print(f"(plot skipped: {e})")


if __name__ == "__main__":
    main()

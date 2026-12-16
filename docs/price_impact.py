"""Generates docs/price-impact.svg and the README table from the exact integer formula of MiniAMM.getAmountOut.

Usage: python docs/price_impact.py [output.svg]   (default: price-impact.svg next to this script)
"""
import sys
from pathlib import Path

RA, RB = 1_000_000, 4_000_000          # the pool from the task: 1 A = 4 B
SPOT = RB / RA

def get_amount_out(a, ri, ro):
    w = a * 997
    return w * ro // (ri * 1000 + w)

rows = []
for pct10 in range(1, 1001):            # 0.1 % .. 100 % of reserveA, step 0.1 %
    a = RA * pct10 // 1000
    out = get_amount_out(a, RA, RB)
    avg = out / a                        # B received per A paid
    after = (RB - out) / (RA + a)        # spot price after the trade
    rows.append((pct10 / 10, a, out, avg, after))

# ---------------- table for the README ----------------
print("| Trade size (A) | % of reserveA | amountOut (B) | Avg price (B per A) | Below spot 4.0 (fee + slippage) | Spot after |")
print("|---:|---:|---:|---:|---:|---:|")
for p in (0.1, 1, 5, 10, 25, 50, 100):
    r = next(x for x in rows if abs(x[0] - p) < 1e-9)
    print(f"| {r[1]:,} | {p:g} % | {r[2]:,} | {r[3]:.4f} | {100*(1-r[3]/SPOT):.2f} % | {r[4]:.4f} |")

# ---------------- SVG ----------------
W, H = 780, 430
L, R, T, B = 64, 170, 64, 62
pw, ph = W - L - R, H - T - B
YMAX = 4.5
x = lambda p: L + pw * p / 100
y = lambda v: T + ph * (1 - v / YMAX)

S1, S2 = "#257de0", "#f47230"
INK, INK2, GRID, SURF = "#191919", "#666666", "#e6e6e6", "#ffffff"
F = 'font-family="-apple-system, Segoe UI, Helvetica, Arial, sans-serif"'

def path(idx):
    pts = [rows[0]] + rows[4::5]
    return "M" + " L".join(f"{x(r[0]):.1f},{y(r[idx]):.1f}" for r in pts)

o = [f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}" width="{W}" height="{H}" role="img" '
     f'aria-label="Price impact on a 1,000,000 A / 4,000,000 B pool: average execution price and post-trade spot price vs trade size">',
     f'<rect width="{W}" height="{H}" rx="10" fill="{SURF}"/>',
     f'<text x="{L}" y="28" {F} font-size="16" font-weight="600" fill="{INK}">Bigger trades get a worse price</text>',
     f'<text x="{L}" y="47" {F} font-size="12" fill="{INK2}">Selling A into a pool of 1,000,000 A / 4,000,000 B (spot 1 A = 4 B), 0.3% fee, exact MiniAMM integer math</text>']
for v in (0, 1, 2, 3, 4):
    o.append(f'<line x1="{L}" x2="{L+pw}" y1="{y(v):.1f}" y2="{y(v):.1f}" stroke="{GRID}" stroke-width="1"/>')
    o.append(f'<text x="{L-10}" y="{y(v)+4:.1f}" {F} font-size="11" fill="{INK2}" text-anchor="end">{v:.1f}</text>')
for p in (0, 20, 40, 60, 80, 100):
    o.append(f'<text x="{x(p):.1f}" y="{T+ph+18}" {F} font-size="11" fill="{INK2}" text-anchor="middle">{p}%</text>')
o.append(f'<line x1="{L}" x2="{L+pw}" y1="{y(0):.1f}" y2="{y(0):.1f}" stroke="#bdbdbd" stroke-width="1"/>')
o.append(f'<text x="{L+pw/2}" y="{H-16}" {F} font-size="12" fill="{INK2}" text-anchor="middle">Trade size, % of reserveA (amountIn / reserveA)</text>')
o.append(f'<text transform="translate(18,{T+ph/2}) rotate(-90)" {F} font-size="12" fill="{INK2}" text-anchor="middle">Price, B per A</text>')
# spot-before reference
o.append(f'<line x1="{L}" x2="{L+pw}" y1="{y(SPOT):.1f}" y2="{y(SPOT):.1f}" stroke="#8c8c8c" stroke-width="1.5" stroke-dasharray="5 4"/>')
o.append(f'<text x="{L+pw+8}" y="{y(SPOT)+4:.1f}" {F} font-size="12" fill="{INK2}">Spot before: 4.0</text>')
# series
o.append(f'<path d="{path(3)}" fill="none" stroke="{S1}" stroke-width="2" stroke-linejoin="round"/>')
o.append(f'<path d="{path(4)}" fill="none" stroke="{S2}" stroke-width="2" stroke-linejoin="round"/>')
end = rows[-1]
o.append(f'<circle cx="{x(100):.1f}" cy="{y(end[3]):.1f}" r="4" fill="{S1}" stroke="{SURF}" stroke-width="2"/>')
o.append(f'<circle cx="{x(100):.1f}" cy="{y(end[4]):.1f}" r="4" fill="{S2}" stroke="{SURF}" stroke-width="2"/>')
o.append(f'<text x="{L+pw+10}" y="{y(end[3])-2:.1f}" {F} font-size="12" fill="{INK}">Average price paid</text>')
o.append(f'<text x="{L+pw+10}" y="{y(end[3])+13:.1f}" {F} font-size="11" fill="{INK2}">{end[3]:.2f} at 100%</text>')
o.append(f'<text x="{L+pw+10}" y="{y(end[4])-2:.1f}" {F} font-size="12" fill="{INK}">Spot after the trade</text>')
o.append(f'<text x="{L+pw+10}" y="{y(end[4])+13:.1f}" {F} font-size="11" fill="{INK2}">{end[4]:.2f} at 100%</text>')
# the task example: 100,000 A (10 %)
ex = next(r for r in rows if abs(r[0] - 10) < 1e-9)
o.append(f'<circle cx="{x(10):.1f}" cy="{y(ex[3]):.1f}" r="4" fill="{S1}" stroke="{SURF}" stroke-width="2"/>')
o.append(f'<line x1="{x(10)+6:.1f}" y1="{y(ex[3]):.1f}" x2="{x(23):.1f}" y2="{y(ex[3]):.1f}" stroke="#9e9e9e" stroke-width="1"/>')
o.append(f'<text x="{x(24):.1f}" y="{y(ex[3])-3:.1f}" {F} font-size="11.5" fill="{INK}">Task example: 100,000 A in, 362,644 B out</text>')
o.append(f'<text x="{x(24):.1f}" y="{y(ex[3])+13:.1f}" {F} font-size="11.5" fill="{INK2}">avg {ex[3]:.3f} B/A, {100*(1-ex[3]/SPOT):.1f}% below spot (0.3% fee + slippage)</text>')
o.append('</svg>')
out_path = Path(sys.argv[1]) if len(sys.argv) > 1 else Path(__file__).with_name("price-impact.svg")
out_path.write_text("\n".join(o) + "\n", encoding="utf-8")

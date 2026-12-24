"""Preview a valid daily conversion chart as SVG."""
import json
import sys


def render(chart):
    days, rates = chart["days"], chart["rates"]
    if (chart["mark"] != "line" or chart["domain"] != [0, 1] or
            chart["unit"] != "percent" or chart["connect_gaps"] is not False or
            chart["title"] != "Daily conversion rate" or len(days) != len(rates)
            or len(days) < 2 or any(type(d) is not int for d in days)):
        raise ValueError("Expected a daily conversion line chart")
    yield '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 800 400" font-family="sans-serif" fill="#183355">'
    yield '<rect width="800" height="400" fill="white"/>'
    yield '<text x="32" y="36" font-size="23" font-weight="bold">Daily conversion rate</text>'
    for p in range(0, 101, 25):
        y = 320 - p*2.5
        yield f'<path d="M76 {y}H760" stroke="#dee6ef"/>'
        yield f'<text x="66" y="{y+5}" text-anchor="end">{p}%</text>'
    last = None
    for i, (d, r) in enumerate(zip(days, rates)):
        x = 76 + 684*i/(len(days)-1)
        yield f'<text x="{x}" y="345" text-anchor="middle">{d}</text>'
        if r is None:
            yield f'<text x="{x}" y="196" text-anchor="middle" fill="#875315">N/A</text>'
            last = None
            continue
        if type(r) not in (int, float) or not 0 <= r <= 1:
            raise ValueError("Invalid rate")
        y = 320 - 250*r
        if last:
            yield f'<path d="M{last} L{x} {y}" stroke="#007969" stroke-width="3"/>'
        yield f'<circle cx="{x}" cy="{y}" r="5" fill="#007969"><title>Day {d}: {r:.2%}</title></circle>'
        last = f"{x} {y}"
    yield '<text x="418" y="380" text-anchor="middle">Day</text></svg>'


if __name__ == "__main__":
    print("\n".join(render(json.load(sys.stdin))))

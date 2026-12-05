#!/usr/bin/env python3
"""Build a 3x3 contact sheet from the Task 3.1 renders."""
import os
import sys
from PIL import Image, ImageDraw, ImageFont

def main():
    if len(sys.argv) < 2:
        print("usage: make_contact_sheet.py <out_dir>")
        return 1
    out_dir = sys.argv[1]
    names = [
        "1_overview_run", "2_weigh_settle", "3_green_to_A",
        "4_blue_to_B", "5_red_to_C", "6_yellow_manual",
        "7_reject_route", "8_protective_stop", "9_process_fault",
    ]
    cell_w, cell_h = 800, 450
    cols, rows = 3, 3
    margin = 14
    label_h = 26
    W = cols * cell_w + (cols + 1) * margin
    H = rows * (cell_h + label_h) + (rows + 1) * margin
    sheet = Image.new("RGB", (W, H), (16, 20, 28))
    draw = ImageDraw.Draw(sheet)
    font = ImageFont.load_default()
    for i, name in enumerate(names):
        path = os.path.join(out_dir, name + ".png")
        if not os.path.exists(path):
            print("MISSING", path)
            continue
        im = Image.open(path).convert("RGB")
        im = im.resize((cell_w, cell_h), Image.LANCZOS)
        r, c = divmod(i, cols)
        x = margin + c * (cell_w + margin)
        y = margin + r * (cell_h + label_h + margin)
        sheet.paste(im, (x, y))
        # thin border
        draw.rectangle([x - 1, y - 1, x + cell_w, y + cell_h],
                       outline=(60, 80, 110), width=1)
        draw.text((x + 2, y + cell_h + 4), name, fill=(220, 228, 240), font=font)
    out_path = os.path.join(out_dir, "contact_sheet.png")
    sheet.save(out_path)
    print("WROTE", out_path, sheet.size)
    return 0

if __name__ == "__main__":
    sys.exit(main())

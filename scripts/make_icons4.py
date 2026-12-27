#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
OldMusic Importer 4 图标生成器
输入: 用户提供的原始设计图（1254x1254，方形画布，四角为纯黑圆角外区域）
处理: 1) 按内容边界裁切成正中方形；2) 四角黑色区域用同排/同列内侧像素延展填充，
         使整张画布成为完整方形（不预做圆角、不留黑边/白边/透明）；
      3) 等比 LANCZOS 缩放，不拉伸不压扁；4) 输出不带 alpha 的 RGB PNG。
输出: pkg4/icons/{Icon.png,Icon@2x.png,Icon-Small.png,Icon-Small@2x.png,Icon-72.png,Icon-72@2x.png}
      reports/icon-512.png（仅预览用，不进 .app）
"""
import hashlib
import os
import sys

from PIL import Image

SRC = sys.argv[1] if len(sys.argv) > 1 else "source-icon.png"
ICON_DIR = sys.argv[2] if len(sys.argv) > 2 else "pkg4/icons"
PREVIEW = sys.argv[3] if len(sys.argv) > 3 else "reports/icon-512.png"

NEAR_BLACK = 24  # 三通道和 <= 该值视为“图标外的黑底”
# 原图自带的圆角亮环（斜边描边）宽度约 8-10 像素，裁切时向内让出，避免在 iOS 圆角之外
# 再看到一圈“内框”；让出后四角由内侧像素延展填平，画布为完整方形。
EDGE_INSET = 0


def is_black(p):
    return (p[0] + p[1] + p[2]) <= NEAR_BLACK


def crop_square(im):
    """按内容边界取正中方形，保证主体不被裁掉。"""
    g = im.convert("L").point(lambda v: 255 if v > 12 else 0)
    bb = g.getbbox()
    if bb is None:
        raise SystemExit("ICON_FAIL: 整张图近似全黑，无法定位内容边界")
    w, h = bb[2] - bb[0], bb[3] - bb[1]
    side = min(w, h)
    cx = bb[0] + w // 2
    cy = bb[1] + h // 2
    left = max(0, cx - side // 2)
    top = max(0, cy - side // 2)
    box = (left, top, left + side, top + side)
    # 向内让出原图自带的圆角描边
    inset = EDGE_INSET
    if side - 2 * inset < 64:
        inset = 0
    box = (box[0] + inset, box[1] + inset, box[2] - inset, box[3] - inset)
    return im.crop(box), bb, (box[0], box[1], box[2] - box[0])


def _clamp(v, lo, hi):
    return lo if v < lo else (hi if v > hi else v)


def extend_edges(im):
    """四角填充：用「同一排深处」和「同一列深处」两个颜色的均值做二维渐变外推。

    直接取边界像素会把原图自带的高光/描边带出去（出亮斑和横向条纹），
    所以取样点向内深入 12% 画布宽，避开描边，再按行列各取一半做混合。
    """
    px = im.load()
    w, h = im.size
    deep = max(24, int(w * 0.12))
    filled = 0
    # 预先求每排/每列的内容区间
    row_span = [None] * h
    for y in range(h):
        x0 = None
        x1 = None
        for x in range(w):
            if not is_black(px[x, y]):
                if x0 is None:
                    x0 = x
                x1 = x
        row_span[y] = (x0, x1)
    col_span = [None] * w
    for x in range(w):
        y0 = None
        y1 = None
        for y in range(h):
            if not is_black(px[x, y]):
                if y0 is None:
                    y0 = y
                y1 = y
        col_span[x] = (y0, y1)

    for y in range(h):
        x0, x1 = row_span[y]
        if x0 is None:
            continue
        rl = px[_clamp(x0 + deep, x0, x1), y]
        rr = px[_clamp(x1 - deep, x0, x1), y]
        for x in range(0, x0):
            if is_black(px[x, y]):
                y0, y1 = col_span[x]
                if y0 is None:
                    px[x, y] = rl
                else:
                    ct = px[x, _clamp(y0 + deep, y0, y1)]
                    px[x, y] = ((rl[0] + ct[0]) // 2, (rl[1] + ct[1]) // 2, (rl[2] + ct[2]) // 2)
                filled += 1
        for x in range(x1 + 1, w):
            if is_black(px[x, y]):
                y0, y1 = col_span[x]
                if y0 is None:
                    px[x, y] = rr
                else:
                    ct = px[x, _clamp(y0 + deep, y0, y1)]
                    px[x, y] = ((rr[0] + ct[0]) // 2, (rr[1] + ct[1]) // 2, (rr[2] + ct[2]) // 2)
                filled += 1
    for x in range(w):
        y0, y1 = col_span[x]
        if y0 is None:
            continue
        ct = px[x, _clamp(y0 + deep, y0, y1)]
        cb = px[x, _clamp(y1 - deep, y0, y1)]
        for y in range(0, y0):
            if is_black(px[x, y]):
                px[x, y] = ct
                filled += 1
        for y in range(y1 + 1, h):
            if is_black(px[x, y]):
                px[x, y] = cb
                filled += 1
    return filled


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 16), b""):
            h.update(chunk)
    return h.hexdigest()


def main():
    im = Image.open(SRC).convert("RGB")
    print("ICON_SOURCE %s size=%dx%d sha256=%s" % (SRC, im.size[0], im.size[1], sha256(SRC)))

    sq, bb, crop_info = crop_square(im)
    print("ICON_BBOX %s  CROP left=%d top=%d side=%d" % (bb, crop_info[0], crop_info[1], crop_info[2]))

    filled = extend_edges(sq)
    print("ICON_CORNER_FILL pixels=%d" % filled)

    px = sq.load()
    w, h = sq.size
    corners = [px[0, 0], px[w - 1, 0], px[0, h - 1], px[w - 1, h - 1]]
    print("ICON_CORNERS_AFTER_FILL %s" % (corners,))
    for c in corners:
        if c[0] + c[1] + c[2] <= NEAR_BLACK:
            raise SystemExit("ICON_FAIL: 角点仍为黑色 %s" % (c,))

    os.makedirs(ICON_DIR, exist_ok=True)
    os.makedirs(os.path.dirname(PREVIEW) or ".", exist_ok=True)

    targets = [
        ("Icon.png", 57),
        ("Icon@2x.png", 114),
        ("Icon-Small.png", 29),
        ("Icon-Small@2x.png", 58),
        ("Icon-72.png", 72),
        ("Icon-72@2x.png", 144),
    ]
    print("ICON_BEGIN")
    for name, size in targets:
        out = os.path.join(ICON_DIR, name)
        sq.resize((size, size), Image.LANCZOS).save(out, "PNG", optimize=True)
        c = Image.open(out)
        print("ICON_FILE %s %dx%d mode=%s bytes=%d sha256=%s"
              % (name, c.size[0], c.size[1], c.mode, os.path.getsize(out), sha256(out)))
        if c.size != (size, size):
            raise SystemExit("ICON_FAIL: 尺寸不符 %s" % name)
        if c.mode != "RGB":
            raise SystemExit("ICON_FAIL: 含 alpha 通道 %s mode=%s" % (name, c.mode))

    sq.resize((512, 512), Image.LANCZOS).save(PREVIEW, "PNG", optimize=True)
    print("ICON_PREVIEW %s bytes=%d sha256=%s" % (PREVIEW, os.path.getsize(PREVIEW), sha256(PREVIEW)))
    print("ICON_OK")


if __name__ == "__main__":
    main()

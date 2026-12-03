#!/usr/bin/env python3
"""Offline art step (Pillow, numpy). make-assets.sh packages the checked-in PNGs for both targets."""
from pathlib import Path
import numpy as np
from PIL import Image, ImageDraw, PngImagePlugin

root = Path(__file__).resolve().parents[1] / 'Poki'
folder = root / 'ActivityBears'
base = Image.open(folder / 'ActivityBear-phone.png')
donor = Image.open(root / 'Bear/PokiBearLids-on-your-phone.png')
assert base.size == (408, 408) and donor.size == (256, 256)
lids = base.copy()
gazes = {name: base.copy() for name in ('FocusBearGlance', 'FocusBearGlanceRight')}
scale = base.width / 256
yy, xx = np.mgrid[:408, :408]
src = np.array(base)
region = np.zeros(base.size, dtype=bool)
for x, y, w, h in ((52, 87, 69, 73), (133, 94, 66, 74)):
    r2 = (((xx + .5) / scale - x - w/2) / (w/2))**2 + (((yy + .5) / scale - y - h/2) / (h/2))**2
    region |= r2 <= 1
    mask = Image.new('L', (408*4, 408*4))
    bounds = tuple(round(v * scale * 4) for v in (x, y, x+w, y+h))
    ImageDraw.Draw(mask).ellipse((bounds[0], bounds[1], bounds[2]-1, bounds[3]-1), fill=255)
    mask = Image.fromarray(np.where(r2 <= 1, np.asarray(mask.resize(base.size, Image.Resampling.LANCZOS)), 0).astype('uint8'))
    lids.paste(donor.resize(base.size, Image.Resampling.LANCZOS), (0, 0), mask)
    strength = np.clip(2 * (1 - r2), 0, 1)
    strength = strength**2 * (3 - 2*strength)
    for name, dx, dy in [('FocusBearGlance', -3.6, 1.0), ('FocusBearGlanceRight', 3.6, -1.0)]:
        sx, sy = xx - scale*dx*strength, yy - scale*dy*strength
        x0, y0 = sx.astype(int), sy.astype(int)
        x1, y1 = np.minimum(x0+1, 407), np.minimum(y0+1, 407)
        fx, fy = (sx-x0)[:, :, None], (sy-y0)[:, :, None]
        pixels = (1-fy)*((1-fx)*src[y0,x0]+fx*src[y0,x1]) + fy*((1-fx)*src[y1,x0]+fx*src[y1,x1])
        gazes[name].paste(Image.fromarray(pixels.round().astype('uint8')), (0, 0), mask)

for name, img in [('FocusBearLids', lids), *gazes.items()]:
    out = np.asarray(img)
    assert np.array_equal(src[~region], out[~region]) and np.array_equal(src[:, :, 3], out[:, :, 3])
    profile = PngImagePlugin.PngInfo()
    profile.add(b'sRGB', bytes([base.info['srgb']]))
    img.save(folder / (name + '.png'), pnginfo=profile)

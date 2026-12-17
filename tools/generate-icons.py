#!/usr/bin/env python3
"""Rebuild assets/*.png and assets/icon.ico from the SVGs.

Needs Pillow and CairoSVG. The results are committed, so builds do not
run this. Sizes up to 24 px come from icon-small.svg.
"""
from pathlib import Path
from io import BytesIO
import struct
import cairosvg
from PIL import Image

ASSETS = Path(__file__).resolve().parents[1] / 'assets'
SIZES = (16, 20, 24, 32, 40, 48, 64, 128, 256)

def render(size):
    source = ASSETS / ('icon-small.svg' if size <= 24 else 'icon.svg')
    # Render at 4x and downsample for clean antialiasing.
    png = cairosvg.svg2png(url=str(source), output_width=size*4, output_height=size*4)
    return Image.open(BytesIO(png)).convert('RGBA').resize((size,size), Image.Resampling.LANCZOS)

def dib(im):
    # Windows ICO DIB: bottom-up BGRA and DWORD-aligned 1bpp AND mask.
    n = im.width
    flipped = im.transpose(Image.Transpose.FLIP_TOP_BOTTOM)
    pixels = flipped.tobytes('raw', 'BGRA')
    stride = ((n + 31) // 32) * 4
    mask = bytearray(stride*n)
    for y in range(n):
        for x in range(n):
            if flipped.getpixel((x,y))[3] == 0:
                mask[y*stride+x//8] |= 0x80 >> (x%8)
    header = struct.pack('<IiiHHIIiiII',40,n,n*2,1,32,0,len(pixels),0,0,0,0)
    return header + pixels + mask

def png_bytes(im):
    b=BytesIO(); im.save(b,format='PNG'); return b.getvalue()

for size in (128, 256):
    render(size).save(ASSETS / f'icon-{size}.png')

frames = [(n, png_bytes(render(n)) if n==256 else dib(render(n))) for n in SIZES]
offset=6+16*len(frames)
entries=[]
for n,data in frames:
    entries.append(struct.pack('<BBBBHHII',n%256,n%256,0,0,1,32,len(data),offset))
    offset+=len(data)
(ASSETS/'icon.ico').write_bytes(struct.pack('<HHH',0,1,len(frames))+b''.join(entries)+b''.join(data for _,data in frames))
with Image.open(ASSETS/'icon.ico') as ico:
    assert ico.ico.sizes() == {(n,n) for n in SIZES}
    for n in SIZES:
        assert ico.ico.getimage((n,n)).size == (n,n)
print('Verified ICO sizes:', SIZES)

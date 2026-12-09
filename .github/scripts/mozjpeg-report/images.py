import math
import sys

from PIL import Image, ImageChops, ImageDraw, ImageFont

FONT = "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf"


def font(size):
    try:
        return ImageFont.truetype(FONT, size)
    except OSError:
        return ImageFont.load_default(size)


def block_differences(a, b):
    diff = ImageChops.difference(a.convert("RGB"), b.convert("RGB"))
    pixels = diff.load()
    width, height = diff.size
    largest, worst, blocks, changed, boxes = 0, (0, 0), 0, 0, []
    for by in range(0, height, 8):
        for bx in range(0, width, 8):
            block = 0
            for y in range(by, min(by + 8, height)):
                for x in range(bx, min(bx + 8, width)):
                    value = max(pixels[x, y])
                    block = max(block, value)
                    changed += value > 0
            if block > 0:
                blocks += 1
                boxes.append((bx, by))
            if block > largest:
                largest, worst = block, (bx, by)
    return largest, worst, blocks, changed, diff, boxes


def psnr(a, b):
    diff = ImageChops.difference(a.convert("RGB"), b.convert("RGB"))
    squares = sum(count * (index % 256) ** 2 for index, count in enumerate(diff.histogram()))
    mse = squares / (diff.size[0] * diff.size[1] * 3)
    return float("inf") if mse == 0 else 10 * math.log10(255 * 255 / mse)


def compare(path_a, path_b):
    largest, worst, blocks, changed, _, _ = block_differences(Image.open(path_a), Image.open(path_b))
    print(f"{largest} {blocks} {changed} {worst[0]} {worst[1]}")


def render(kind, path):
    if kind == "text":
        image = Image.new("L", (640, 256), 255)
        draw = ImageDraw.Draw(image)
        lines = [(12, "The quick brown fox jumps over the lazy dog. 0123456789"), (16, "Pack my box with five dozen liquor jugs."),
                 (22, "Sphinx of black quartz, judge my vow."), (30, "JPEG overshoot deringing"), (44, "Wavy Typography")]
        y = 6
        for size, text in lines:
            draw.text((8, y), text, fill=0, font=font(size))
            y += size + 14
    else:
        image = Image.new("RGB", (640, 256), (255, 255, 255))
        draw = ImageDraw.Draw(image)
        for i, colour in enumerate([(0, 0, 0), (20, 20, 90), (90, 10, 10), (0, 60, 0)]):
            draw.line([(10 + 150 * i, 20), (140 + 150 * i, 236)], fill=colour, width=1 + i)
            draw.rectangle([20 + 150 * i, 40, 110 + 150 * i, 120], outline=colour, width=2)
            draw.ellipse([30 + 150 * i, 140, 120 + 150 * i, 230], outline=colour, width=3)
            draw.line([(5, 130 + 10 * i), (635, 130 + 10 * i)], fill=colour, width=1)
    image.save(path)


def panel(image, box, scale, label):
    crop = image.convert("RGB").crop(box)
    crop = crop.resize((crop.size[0] * scale, crop.size[1] * scale), Image.NEAREST)
    canvas = Image.new("RGB", (crop.size[0], crop.size[1] + 22), (255, 255, 255))
    canvas.paste(crop, (0, 22))
    ImageDraw.Draw(canvas).text((4, 3), label, fill=(0, 0, 0), font=font(14))
    return canvas


def visual(source_path, c_path, simd_path, prefix, title):
    source, c, simd = Image.open(source_path), Image.open(c_path), Image.open(simd_path)
    largest, worst, blocks, changed, diff, boxes = block_differences(c, simd)
    width, height = c.size
    side = min(48, width, height)
    x0 = min(max(worst[0] + 4 - side // 2, 0), width - side)
    y0 = min(max(worst[1] + 4 - side // 2, 0), height - side)
    box = (x0, y0, x0 + side, y0 + side)
    scale = max(1, 288 // side)
    amplified = diff.point(lambda v: min(255, v * 4))
    panels = [panel(source, box, scale, "source"), panel(c, box, scale, "C forward DCT"), panel(simd, box, scale, "SIMD forward DCT"),
              panel(amplified, box, scale, "difference x4")]
    strip = Image.new("RGB", (sum(p.size[0] for p in panels) + 8 * (len(panels) - 1), panels[0].size[1] + 26), (255, 255, 255))
    ImageDraw.Draw(strip).text((4, 4), f"{title}; crop at ({x0}, {y0}), {side}x{side} pixels, scaled {scale}x", fill=(0, 0, 0), font=font(14))
    x = 0
    for p in panels:
        strip.paste(p, (x, 26))
        x += p.size[0] + 8
    strip.save(f"{prefix}-crop.png")
    overview_scale = 2
    halves = []
    for image, label in ((c, "C forward DCT"), (simd, "SIMD forward DCT, differing 8x8 blocks outlined")):
        scaled = image.convert("RGB").resize((width * overview_scale, height * overview_scale), Image.NEAREST)
        draw = ImageDraw.Draw(scaled)
        if image is simd:
            for bx, by in boxes:
                draw.rectangle([bx * overview_scale - 2, by * overview_scale - 2, (bx + 8) * overview_scale + 1, (by + 8) * overview_scale + 1],
                               outline=(230, 0, 0), width=2)
        labelled = Image.new("RGB", (scaled.size[0], scaled.size[1] + 22), (255, 255, 255))
        labelled.paste(scaled, (0, 22))
        ImageDraw.Draw(labelled).text((4, 3), f"{title}: {label}", fill=(0, 0, 0), font=font(14))
        halves.append(labelled)
    overview = Image.new("RGB", (halves[0].size[0], halves[0].size[1] * 2 + 8), (255, 255, 255))
    overview.paste(halves[0], (0, 0))
    overview.paste(halves[1], (0, halves[0].size[1] + 8))
    overview.save(f"{prefix}-overview.png")
    amplified.save(f"{prefix}-difference.png")
    c.convert("RGB").save(f"{prefix}-c.png")
    simd.convert("RGB").save(f"{prefix}-simd.png")
    print(f"{title}: {width}x{height}, largest pixel difference {largest}, {blocks} blocks and {changed} pixels differ; "
          f"PSNR against the source: C {psnr(source, c):.2f} dB, SIMD {psnr(source, simd):.2f} dB")


def convert(source, target):
    Image.open(source).convert("RGB").save(target)


command = sys.argv[1]
if command == "compare":
    compare(*sys.argv[2:4])
elif command == "render":
    render(*sys.argv[2:4])
elif command == "visual":
    visual(*sys.argv[2:7])
elif command == "convert":
    convert(*sys.argv[2:4])
else:
    sys.exit(f"unknown command {command}")

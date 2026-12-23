"""アプリアイコンの元絵（1つ）から、全サイズを書き出す。

使い方：python3 design/icon/build.py（Google Chrome と Pillow が要る）
絵は108×108。端末が見せるのは中央の72×72なので、大事なものは半径33の円に収める。
"""
import subprocess
import tempfile
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw

ROOT = Path(__file__).resolve().parents[2]
CHROME = '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'
DESK, INK, SEAL = '#D3D8DB', '#1D2124', '#BF3420'
PX = 20  # 108の絵の1あたりの画素
SIGN = ('M0 13 C9 9 19 -3 15 -8 C11 -12 2 0 4 9 C6 17 13 11 17 6 '
        'C20 2 23 4 21 8 C19 13 24 13 28 9 C31 6 34 7 39 4')


def svg(paper, ink, seal, back='', shadow=True):
    f = ('<defs><filter id="s" x="-50%" y="-50%" width="200%" height="200%">'
         '<feDropShadow dx="0" dy="2.2" stdDeviation="2.6" flood-color="#1D2124" '
         'flood-opacity=".28"/></filter></defs>') if shadow else ''
    a = ' filter="url(#s)"' if shadow else ''
    return (f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 108 108">{f}{back}'
            f'<rect x="35" y="28" width="38" height="52" fill="{paper}"{a}/>'
            f'<path d="M41 38H61M41 45.5H67" stroke="{ink}" stroke-width="3.6"/>'
            f'<path transform="translate(40.5 64.5) scale(.69)" d="{SIGN}" fill="none" '
            f'stroke="{seal}" stroke-width="4.2" stroke-linecap="round" '
            'stroke-linejoin="round"/></svg>\n')


def render(text, tmp, name):
    n = 108 * PX
    page, out = tmp / f'{name}.html', tmp / f'{name}.png'
    page.write_text(f'<style>body{{margin:0}}svg{{display:block;width:{n}px}}</style>{text}')
    p = subprocess.Popen(
        [CHROME, '--headless', '--disable-gpu', '--no-first-run',
         f'--user-data-dir={tmp / "profile"}', '--default-background-color=00000000',
         f'--window-size={n},{n}', f'--screenshot={out}', page.as_uri()],
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    try:
        p.wait(30)
    except subprocess.TimeoutExpired:
        p.kill()
    return Image.open(out).convert('RGBA').crop((0, 0, n, n))


def center(im, size):
    m = (108 - size) * PX // 2
    return im.crop((m, m, im.width - m, im.height - m))


def rounded(im, ratio):
    mask = Image.new('L', im.size, 0)
    ImageDraw.Draw(mask).rounded_rectangle(
        (0, 0, im.width - 1, im.height - 1), im.width * ratio, fill=255)
    im = im.copy()
    im.putalpha(mask)
    return im


def save(im, path, size, rgb=False):
    im = im.resize((size, size), Image.LANCZOS)
    (im.convert('RGB') if rgb else im).save(ROOT / path, optimize=True)


def main():
    back = f'<rect width="108" height="108" fill="{DESK}"/>'
    full_svg = svg('#fff', INK, SEAL, back)
    (Path(__file__).parent / 'app_icon.svg').write_text(full_svg)
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as d:
        tmp = Path(d)
        full = render(full_svg, tmp, 'full')
        front = render(svg('#fff', INK, SEAL), tmp, 'front')
        # 単色版：紙の形から、線とサインを抜く
        cut = render(svg('#fff', '#000', '#000', shadow=False), tmp, 'cut')
    mono = Image.new('RGBA', cut.size, 'white')
    mono.putalpha(ImageChops.multiply(cut.getchannel('R'), cut.getchannel('A')))

    square = center(full, 72)
    soft, circle = rounded(square, .22), rounded(square, .5)

    res = 'app/android/app/src/main/res/mipmap-'
    for name, k in [('mdpi', 2), ('hdpi', 3), ('xhdpi', 4), ('xxhdpi', 6), ('xxxhdpi', 8)]:
        save(soft, f'{res}{name}/ic_launcher.png', 24 * k)
        save(circle, f'{res}{name}/ic_launcher_round.png', 24 * k)
        save(front, f'{res}{name}/ic_launcher_foreground.png', 54 * k)
        save(mono, f'{res}{name}/ic_launcher_monochrome.png', 54 * k)

    # iOSは角を端末が丸める。透明は使えない
    for f in (ROOT / 'app/ios/Runner/Assets.xcassets/AppIcon.appiconset').glob('*.png'):
        save(square, f, Image.open(f).width, rgb=True)
    # Macは周りに余白を持つ角丸
    mac = Image.new('RGBA', (1024, 1024))
    mac.paste(rounded(square, .225).resize((824, 824), Image.LANCZOS), (100, 100))
    for f in (ROOT / 'app/macos/Runner/Assets.xcassets/AppIcon.appiconset').glob('*.png'):
        save(mac, f, Image.open(f).width)

    save(soft, 'app/web/favicon.png', Image.open(ROOT / 'app/web/favicon.png').width)
    for s in (192, 512):
        save(soft, f'app/web/icons/Icon-{s}.png', s)
        save(center(full, 84), f'app/web/icons/Icon-maskable-{s}.png', s)
    soft.resize((256, 256), Image.LANCZOS).save(
        ROOT / 'app/windows/runner/resources/app_icon.ico',
        sizes=[(s, s) for s in (16, 32, 48, 256)])
    save(square, 'store/icon-512.png', 512, rgb=True)


if __name__ == '__main__':
    main()

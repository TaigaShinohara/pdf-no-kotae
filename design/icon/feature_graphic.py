"""ストアの横長画像（1024×500）を書き出す。色とサインの形はアイコンと同じものを使う。

使い方：python3 design/icon/feature_graphic.py（Google Chrome と Pillow が要る）
端は表示場所によって切れるので、文字とサインは端から60以上離す。
"""
import subprocess
import tempfile
from pathlib import Path

from PIL import Image

from build import CHROME, DESK, INK, ROOT, SEAL, SIGN

W, H = 1024, 500
FONT = "'Hiragino Sans','Noto Sans JP',sans-serif"
# 書類の行（y, 右端）。紙の上は画面の外へ続く
LINES = [(18, 876), (58, 850), (98, 876), (138, 760)]

ART = (
    f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 {W} {H}">'
    '<defs><filter id="s" x="-20%" y="-20%" width="140%" height="140%">'
    f'<feDropShadow dx="0" dy="10" stdDeviation="13" flood-color="{INK}" '
    'flood-opacity=".26"/></filter></defs>'
    f'<rect width="{W}" height="{H}" fill="{DESK}"/>'
    '<rect x="580" y="-60" width="352" height="486" fill="#fff" filter="url(#s)"/>'
    f'<path d="{"".join(f"M636 {y}H{x}" for y, x in LINES)}" '
    f'stroke="{INK}" stroke-width="8"/>'
    f'<path d="M636 352H876" stroke="{INK}" stroke-width="3"/>'
    f'<path transform="translate(652 292) scale(5.3)" d="{SIGN}" fill="none" '
    f'stroke="{SEAL}" stroke-width="3" stroke-linecap="round" stroke-linejoin="round"/>'
    f'<g font-family="{FONT}" fill="{INK}">'
    '<text x="72" y="244" font-size="72" font-weight="700">PDFのこたえ</text>'
    '<text x="75" y="312" font-size="36" font-weight="600">サインして、すぐ返す。</text>'
    '</g></svg>')


def main():
    with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as d:
        page, out = Path(d, 'p.html'), Path(d, 'p.png')
        page.write_text('<meta charset="utf-8"><style>body{margin:0}'
                        f'svg{{display:block;width:{W}px}}</style>{ART}')
        p = subprocess.Popen(
            [CHROME, '--headless', '--disable-gpu', '--no-first-run',
             f'--user-data-dir={d}/profile', '--force-device-scale-factor=2',
             f'--window-size={W},{H + 200}', f'--screenshot={out}', page.as_uri()],
            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            p.wait(30)
        except subprocess.TimeoutExpired:
            p.kill()
        im = Image.open(out).convert('RGB').crop((0, 0, W * 2, H * 2))
    im.resize((W, H), Image.LANCZOS).save(ROOT / 'store/feature-graphic.png', optimize=True)


if __name__ == '__main__':
    main()

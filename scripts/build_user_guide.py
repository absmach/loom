#!/usr/bin/env python3
# Copyright (c) Abstract Machines
# SPDX-License-Identifier: Apache-2.0

"""Build/check the bundled, offline user handbook. Pandoc is a docs-only dependency."""
import argparse
import html
import re
import subprocess
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SOURCE = ROOT / 'docs/user'
OUTPUT = ROOT / 'packages/loom_dashboard/priv/guide'


def build():
    body = subprocess.check_output([
        'pandoc', str(SOURCE / 'guide.md'), '--from=markdown+fenced_divs',
        '--to=html5', '--section-divs', '--wrap=none',
    ], text=True, cwd=SOURCE)
    # Pandoc emits column-width style attributes. Keep all styling in the local
    # stylesheet so the reader works with a strict, inline-free content policy.
    body = re.sub(r' style="[^"]*"', '', body)
    chapters = re.findall(r'<section id="([^"]+)" class="level2">\s*<h2>(.*?)</h2>', body)
    if not chapters:
        raise RuntimeError('Guide must have named chapters')
    toc = '<ol>' + ''.join(f'<li><a href="#{key}">{title}</a></li>' for key, title in chapters) + '</ol>'
    # Diagrams are local vector assets. All app/asset prefixes are supplied by the router.
    def diagram(match):
        image = match[0]
        name = match[1]
        if not (SOURCE / name).is_file():
            raise RuntimeError(f'Missing diagram: {name}')
        image = image.replace(f'src="{name}"', f'src="{{{{guide_base}}}}/{name}"')
        return (f'<a class="diagram-link" href="{{{{guide_base}}}}/{name}" target="_blank" rel="noopener" '
                f'aria-label="Open {html.escape(name.removesuffix(".svg").replace("-", " "))} diagram at full size">{image}</a>'
                '<span class="diagram-hint">Illustration · Open diagram at full size ↗</span>')
    body = re.sub(r'<img src="([^"/]+\.svg)"[^>]*>', diagram, body)
    page = (SOURCE / 'template.html').read_text().replace('%TOC%', toc).replace('%BODY%', body).replace('%CHAPTER_COUNT%', str(len(chapters)))
    files = {'index.html': page.encode()}
    for file in [SOURCE / 'guide.css', SOURCE / 'guide.js', *sorted(SOURCE.glob('*.svg'))]:
        files[file.name] = file.read_bytes()
    return files, len(chapters)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--check', action='store_true', help='Fail if committed assets differ from their source')
    args = parser.parse_args()
    files, chapters = build()
    if args.check:
        changed = [name for name, data in files.items() if not (OUTPUT / name).is_file() or (OUTPUT / name).read_bytes() != data]
        extra = [p.name for p in OUTPUT.iterdir() if p.is_file() and p.name not in files] if OUTPUT.exists() else []
        if changed or extra:
            print('User guide needs rebuilding:', ', '.join(changed + extra))
            return 1
    else:
        OUTPUT.mkdir(parents=True, exist_ok=True)
        for name, data in files.items():
            (OUTPUT / name).write_bytes(data)
    diagrams = sum(name.endswith('.svg') and name != 'mark.svg' for name in files)
    print(f'User guide {"is current" if args.check else "built"}: {chapters} chapters, {diagrams} diagrams; no runtime Pandoc dependency.')
    return 0


if __name__ == '__main__':
    raise SystemExit(main())

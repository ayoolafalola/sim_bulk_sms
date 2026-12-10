#!/usr/bin/env python3
"""Updates the Google Play store listing text from docs/play/store_listing.md.

Sets the app name, short description and full description of the default
language listing through the Play Developer API (same service account as
tool/play_upload.py), then commits the edit, which Google reviews like any
listing change.

    python3 tool/play_listing.py            # show what would change
    python3 tool/play_listing.py --commit   # change it
"""
import argparse
import json
import os
import re
import sys

sys.path.insert(0, os.path.dirname(__file__))
from play_upload import API, DEFAULT_KEY, PACKAGE, access_token, prefer_ipv4, request  # noqa: E402

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
DOC = os.path.join(ROOT, 'docs', 'play', 'store_listing.md')


def listing_from_doc():
    doc = open(DOC).read()
    title = re.search(r'\| App name \([^)]*\) \| `([^`]+)`', doc).group(1)
    short = re.search(r'\| Short description \([^)]*\) \| `([^`]+)`', doc).group(1)
    full = re.search(r'## Full description \([^)]*\)\n\n```\n(.*?)\n```', doc, re.S).group(1)
    assert len(title) <= 30 and len(short) <= 80 and len(full) <= 4000
    return {'title': title, 'shortDescription': short, 'fullDescription': full}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--commit', action='store_true', help='apply the change (default: dry run)')
    parser.add_argument('--key', default=os.environ.get('PLAY_SERVICE_ACCOUNT_JSON', DEFAULT_KEY))
    args = parser.parse_args()

    prefer_ipv4()
    key = json.load(open(args.key))
    auth = {'Authorization': f'Bearer {access_token(key)}'}
    json_headers = {**auth, 'Content-Type': 'application/json'}
    wanted = listing_from_doc()

    base = f'{API}/androidpublisher/v3/applications/{PACKAGE}/edits'
    edit_id = request('POST', base, b'{}', json_headers)['id']
    try:
        details = request('GET', f'{base}/{edit_id}/details', headers=auth)
        language = details['defaultLanguage']
        current = request('GET', f'{base}/{edit_id}/listings/{language}', headers=auth)
        changed = [k for k in wanted if current.get(k, '') != wanted[k]]
        for k in wanted:
            mark = 'change' if k in changed else 'same  '
            print(f'{mark} {k}: {current.get(k, "")[:70]!r} -> {wanted[k][:70]!r}')
        if not changed:
            print('Listing already up to date.')
            return
        if not args.commit:
            print('Dry run: nothing changed. Run with --commit to apply.')
            return
        request('PATCH', f'{base}/{edit_id}/listings/{language}',
                json.dumps(wanted).encode(), json_headers)
        request('POST', f'{base}/{edit_id}:commit', b'', json_headers)
        edit_id = None
        print(f'✓ Play listing ({language}) updated: {", ".join(changed)}. Google reviews listing changes before they show.')
    finally:
        if edit_id:
            request('DELETE', f'{base}/{edit_id}', headers=auth)


if __name__ == '__main__':
    main()

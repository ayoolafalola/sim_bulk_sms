# Publishing the privacy policy and terms

The live pages are published from `site/` by `tool/deploy_site.sh` (also run by `tool/release.sh`):

| Source (edit this) | URL |
| --- | --- |
| `site/privacy/index.html` | https://messages.comeriver.com/privacy |
| `site/terms/index.html` | https://messages.comeriver.com/terms |

`docs/privacy/index.html` and `docs/terms/index.html` are copies kept for reference; copy `site/` over them after
an edit. These URLs are used in Play Console, the store
listing and the Google OAuth consent screen; they must be live before submitting either.

Update the "Effective" date at the top of a page whenever its content changes.

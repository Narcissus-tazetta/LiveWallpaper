# Release & Signing Runbook

## Release Workflow

Releases are published from `main` via the manual GitHub Actions workflow [`.github/workflows/release.yml`](../.github/workflows/release.yml) (`workflow_dispatch`, input: `version`, e.g. `1.2.3`).

1. **`build-and-publish`** (macOS runner, Xcode 26.5):
   - Validates `version` with `scripts/derive_build_number.sh` and checks whether tag `v<version>` already exists or is already published.
   - Decodes `MACOS_CERTIFICATE_P12` into a temporary keychain and verifies it holds `CODESIGN_IDENTITY`.
   - Builds the universal `.app`, embeds `LiveWallpaperQuickLook.appex` and `LiveWallpaperScriptHelper.xpc` with their entitlements, signs the bundle via `scripts/package_zip.sh`, and creates the `.zip` and `.dmg`.
   - Verifies `--verify --deep --strict`, `Authority=LiveWallpaper Release`, and the exact leaf certificate SHA-1 (`CODESIGN_IDENTITY`).
   - Generates release notes (`scripts/generate_release_notes.sh`) and publishes GitHub Release `v<version>`.
2. **`publish-download-links`**:
   - Downloads the published `.zip` asset.
   - If `v<version>` is the latest release, generates `Casks/livewallpaper.rb` via `scripts/generate_homebrew_cask.sh` and pushes it to the external tap repository **`Narcissus-tazetta/homebrew-tap`** via `scripts/publish_homebrew_tap.sh`.
   - Signs the `.zip` with Sparkle Ed25519 via `scripts/sign_zip.py` (using `cryptography==46.0.5`), generates `docs/appcast.xml` via `scripts/generate_appcast.sh`, and commits it to `main` via `scripts/publish_appcast.sh`.
   - Triggers [`.github/workflows/pages.yml`](../.github/workflows/pages.yml) to deploy the updated site to Cloudflare Pages.

`Narcissus-tazetta/homebrew-tap` is an external GitHub repository; this repository does not track a local `homebrew-tap/` copy.

## Required Secrets & Variables

| Name | Scope | Purpose |
| --- | --- | --- |
| `CODESIGN_IDENTITY` | `release.yml` env | SHA-1 fingerprint of the self-signed `LiveWallpaper Release` certificate (`3E072CC89C6B638540E2B82AF5A3163B1759F844`). |
| `MACOS_CERTIFICATE_P12` | GitHub secret | Base64-encoded PKCS#12 export of the `LiveWallpaper Release` certificate and private key. |
| `MACOS_CERTIFICATE_PASSWORD` | GitHub secret | Password for `MACOS_CERTIFICATE_P12`. |
| `SPARKLE_PUBLIC_ED_KEY` | GitHub secret | Ed25519 public key embedded into `Info.plist` (`SUPublicEDKey`) for Sparkle update verification. |
| `SPARKLE_PRIVATE_ED_KEY` | GitHub secret | Ed25519 private key (PEM or raw base64 body) used by `scripts/sign_zip.py` to sign release archives. |
| `HOMEBREW_TAP_TOKEN` | GitHub secret (optional) | Token with write access to `Narcissus-tazetta/homebrew-tap` (falls back to `GITHUB_TOKEN` when unset). |
| `CLOUDFLARE_ACCOUNT_ID` | GitHub variable | Cloudflare account ID for `pages.yml`. |
| `CLOUDFLARE_API_TOKEN` | GitHub secret | Cloudflare API token with Pages deploy access for `pages.yml`. |

## Certificate & Key Rotation

### `MACOS_CERTIFICATE_P12` (`CODESIGN_IDENTITY`)

macOS binds privacy permissions (such as Accessibility) to the exact certificate fingerprint. Rotating this certificate forces existing users to re-grant privacy permissions after updating.

1. Generate a new self-signed code-signing certificate named `LiveWallpaper Release` and export it as `.p12`.
2. Record its SHA-1 fingerprint:
   ```bash
   openssl pkcs12 -in release.p12 -nokeys -nodes | openssl x509 -noout -fingerprint -sha1
   ```
3. Base64-encode the `.p12` without line breaks and update the GitHub secrets `MACOS_CERTIFICATE_P12` and `MACOS_CERTIFICATE_PASSWORD`:
   ```bash
   base64 < release.p12 | tr -d '\n' | pbcopy
   ```
4. Update `CODESIGN_IDENTITY` in `.github/workflows/release.yml` (remove colons from the SHA-1 fingerprint) and verify `codesign -d -r-` matches on the next release.

### `SPARKLE_PRIVATE_ED_KEY` / `SPARKLE_PUBLIC_ED_KEY`

Rotating the Sparkle Ed25519 key pair prevents older app installs from validating updates signed with the new key; only rotate during a planned breaking transition.

1. Generate a new Ed25519 key pair with OpenSSL (or Sparkle's `generate_keys`):
   ```bash
   openssl genpkey -algorithm ED25519 -out sparkle-private.pem
   openssl pkey -in sparkle-private.pem -pubout -out sparkle-public.pem
   ```
2. Update `SPARKLE_PRIVATE_ED_KEY` with the contents of `sparkle-private.pem` and `SPARKLE_PUBLIC_ED_KEY` with the base64 public key from `sparkle-public.pem`.
3. Do not commit `.pem` or `.p12` files to the repository.

#!/usr/bin/env bash
set -euo pipefail

REPO="felipebz/javm"
MODE="${1:-latest}"
VERIFY_ATTESTATION="${JAVM_VERIFY_ATTESTATION:-0}"

case "$VERIFY_ATTESTATION" in
  0|1) ;;
  *)
    echo "JAVM_VERIFY_ATTESTATION must be 0 or 1." >&2
    exit 1
    ;;
esac

OS="$(uname | tr '[:upper:]' '[:lower:]')"
ARCH="$(uname -m)"

case "$ARCH" in
  x86_64) ARCH="x86_64" ;;
  aarch64|arm64) ARCH="arm64" ;;
  *) echo "Unsupported architecture: $ARCH" >&2; exit 1 ;;
esac

FILENAME="javm-${OS}-${ARCH}.tar.gz"

if [[ "$OS" == "linux" || "$OS" == "darwin" ]]; then
  INSTALL_DIR="$HOME/.local/bin"
  XDG_DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
  DOC_DIR="$XDG_DATA_HOME/doc/javm"
else
  echo "Unsupported OS: $OS" >&2
  exit 1
fi
mkdir -p "$INSTALL_DIR"

SAFE_TMP="${XDG_CACHE_HOME:-$HOME/.cache}/javm-tmp"
mkdir -p "$SAFE_TMP"
TMPROOT="$(mktemp -d "$SAFE_TMP/install-XXXXXX")"
DOWNLOAD_DIR="$TMPROOT/download"
EXTRACT_DIR="$TMPROOT/extract"

mkdir -p "$DOWNLOAD_DIR" "$EXTRACT_DIR"

TARBALL_PATH="$DOWNLOAD_DIR/$FILENAME"

cleanup() {
  rm -rf "$TMPROOT"
}
trap cleanup EXIT

echo "Installing javm [$MODE] for $OS/$ARCH → $INSTALL_DIR"

download_nightly() {
  if ! command -v gh >/dev/null 2>&1; then
    echo "GitHub CLI (gh) is required for nightly install" >&2
    exit 1
  fi

  local run_id run_filter
  run_filter="[.workflow_runs[] | select(.head_branch == \"main\" and .head_repository.full_name == \"$REPO\" and (.event == \"push\" or .event == \"schedule\" or .event == \"workflow_dispatch\") and .conclusion == \"success\")] | .[0].id // empty"
  if ! run_id="$(gh api "repos/$REPO/actions/workflows/build.yml/runs?branch=main&status=success&per_page=30" \
        --jq "$run_filter")" || [[ -z "$run_id" ]]; then
    echo "No successful Build run on main found for nightly install." >&2
    exit 1
  fi
  echo "Using Build run $run_id from main."

  echo "Downloading nightly artifact..."
  if ! gh run download "$run_id" \
        --repo "$REPO" \
        --name "javm-${OS}-${ARCH}" \
        --dir "$DOWNLOAD_DIR" >/dev/null 2>&1; then
    echo "Failed to download nightly artifact javm-${OS}-${ARCH}" >&2
    exit 1
  fi

  # garantir que o arquivo esperado existe
  if [[ ! -f "$TARBALL_PATH" ]]; then
    echo "Nightly artifact not found at $TARBALL_PATH" >&2
    exit 1
  fi

  CHECKSUM_PATH=""
  for checksum_path in "$DOWNLOAD_DIR"/javm_*_checksums.txt; do
    if [[ -f "$checksum_path" ]]; then
      CHECKSUM_PATH="$checksum_path"
      break
    fi
  done
  if [[ -z "$CHECKSUM_PATH" ]]; then
    echo "Nightly checksum file not found in downloaded artifact." >&2
    exit 1
  fi

  RELEASE_TAG="nightly"
}

get_latest_tag() {
  curl -fsSL "https://api.github.com/repos/$REPO/releases/latest" \
    | sed -n 's/^[[:space:]]*"tag_name":[[:space:]]*"\([^"]*\)".*/\1/p' \
    | head -n1
}

download_release() {
  local tag="$1"
  local version_no_v="${tag#v}"

  local tar_url="https://github.com/$REPO/releases/download/$tag/$FILENAME"
  local checksum_filename="javm_${version_no_v}_checksums.txt"
  local checksum_url="https://github.com/$REPO/releases/download/$tag/$checksum_filename"

  echo "Downloading $FILENAME from release $tag..."
  if ! curl -fsSL -o "$TARBALL_PATH" "$tar_url"; then
    echo "Failed to download release $tag" >&2
    exit 1
  fi

  echo "Downloading checksum file..."
  if ! curl -fsSL -o "$DOWNLOAD_DIR/$checksum_filename" "$checksum_url"; then
    echo "Failed to download checksum file for $tag" >&2
    exit 1
  fi

  RELEASE_TAG="$tag"
  CHECKSUM_PATH="$DOWNLOAD_DIR/$checksum_filename"
}

calc_sha256() {
  local file="$1"
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  else
    echo "No sha256sum or shasum found on this system." >&2
    exit 1
  fi
}

verify_checksum() {
  local tarball="$1"
  local checksum_file="$2"
  local expected_name="$3"

  if [[ -z "$checksum_file" || ! -f "$checksum_file" ]]; then
    echo "Checksum file not found: $checksum_file" >&2
    exit 1
  fi

  local line
  line="$(grep -E "[[:xdigit:]]+[[:space:]]+$expected_name\$" "$checksum_file" || true)"
  if [[ -z "$line" ]]; then
    echo "Could not find checksum entry for $expected_name in $(basename "$checksum_file")" >&2
    exit 1
  fi

  local expected_hash
  expected_hash="$(echo "$line" | awk '{print $1}' | tr 'A-F' 'a-f')"

  local actual_hash
  actual_hash="$(calc_sha256 "$tarball" | tr 'A-F' 'a-f')"

  if [[ "$actual_hash" != "$expected_hash" ]]; then
    echo "Checksum mismatch! expected $expected_hash got $actual_hash" >&2
    exit 1
  fi

  echo "Checksum OK."
}

extract_to_temp() {
  tar -xzf "$TARBALL_PATH" -C "$EXTRACT_DIR"
}

verify_attestation() {
  local artifact="$1"

  if [[ "$VERIFY_ATTESTATION" != "1" ]]; then
    echo "Provenance verification skipped. Set JAVM_VERIFY_ATTESTATION=1 to verify with GitHub CLI."
    return
  fi

  if ! command -v gh >/dev/null 2>&1; then
    echo "GitHub CLI (gh) is required when JAVM_VERIFY_ATTESTATION=1." >&2
    exit 1
  fi

  if [[ ! -f "$artifact" ]]; then
    echo "Artifact not found; cannot verify attestation: $artifact" >&2
    exit 1
  fi

  echo "Verifying attestation and provenance..."
  if ! gh attestation verify \
        --repo "$REPO" \
        "$artifact" >/dev/null; then
    echo "Attestation verification failed." >&2
    exit 1
  fi

  echo "Attestation OK."
}

install_to_final() {
  echo "Installing binary to $INSTALL_DIR ..."

  local binary_src
  binary_src="$(find "$EXTRACT_DIR" -type f -name javm | head -n1 || true)"

  if [[ -z "$binary_src" ]]; then
     echo "Error: Binary 'javm' not found in extracted files." >&2
     exit 1
  fi

  if command -v install >/dev/null; then
    install -m 755 "$binary_src" "$INSTALL_DIR/javm"
  else
    cp "$binary_src" "$INSTALL_DIR/javm"
    chmod +x "$INSTALL_DIR/javm"
  fi

  mkdir -p "$DOC_DIR"

  find "$EXTRACT_DIR" -maxdepth 2 -type f \( -iname "LICENSE*" \) \
    -exec cp {} "$DOC_DIR/" \; || true
}

# --- fluxo principal ---

case "$MODE" in
  nightly)
    download_nightly
    verify_checksum "$TARBALL_PATH" "$CHECKSUM_PATH" "$FILENAME"
    verify_attestation "$TARBALL_PATH"
    extract_to_temp
    ;;
  latest)
    TAG="$(get_latest_tag)"
    if [[ -z "$TAG" || "$TAG" == "null" ]]; then
      echo "Could not determine latest release tag" >&2
      exit 1
    fi
    download_release "$TAG"
    verify_checksum "$TARBALL_PATH" "$CHECKSUM_PATH" "$FILENAME"
    verify_attestation "$TARBALL_PATH"
    extract_to_temp
    ;;
  v*|[0-9]*)
    TAG="$MODE"
    download_release "$TAG"
    verify_checksum "$TARBALL_PATH" "$CHECKSUM_PATH" "$FILENAME"
    verify_attestation "$TARBALL_PATH"
    extract_to_temp
    ;;
  *)
    echo "Usage: $0 [nightly|latest|<version>]" >&2
    exit 1
    ;;
esac

install_to_final

if ! command -v javm >/dev/null 2>&1; then
  echo ""
  echo "⚠ $INSTALL_DIR is not in your PATH."
  echo "   Add this line to your shell config (e.g. ~/.bashrc, ~/.zshrc, ~/.config/fish/config.fish):"
  echo "   export PATH=\"\$PATH:$INSTALL_DIR\""
  echo ""
fi

echo "✅ javm installed successfully."

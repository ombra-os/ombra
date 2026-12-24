#!/bin/bash
# auto-apps.sh — publish a new signed app list when Tor Browser, Feather, SimpleX or Electrum has a new stable release.
# Run daily by .github/workflows/app-updates.yml. Entries of apps that did not change are copied from the live list.
# A new version is listed only after its upstream signature verifies against the fingerprints in build/pins/ (SimpleX
# signs no arm64 build: its file must match the digest GitHub records). An app that fails keeps its live entry and the
# run exits 1. DRY_RUN=1 stops before the upload.
# Environment: UPDATE_SIGNING_KEY (PEM text), OMBRA_KEY_PASS, and the R2_* settings of scripts/upload-r2.sh.
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"; REPO="$(cd "$HERE/../.." && pwd)"
PUBKEY="${OMBRA_UPDATE_PUBKEY:-$REPO/build/update-pubkey.pem}"
LIVE="${APPS_BASE_URL:-https://dl.ombra-os.org/updates}"
APPS="torbrowser feather simplex electrum"
DAYS=365; RENEW_DAYS=30
umask 077
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
export GNUPGHOME="$T/gnupg"; mkdir "$GNUPGHOME"

die() { echo "FATAL: $*" >&2; exit 1; }
kv() { awk -F= -v k="$2" '$1 == k { sub(/^[^=]*=/, ""); print; exit }' "$1"; }
pin() { kv "$REPO/build/pins/$1.txt" "$2"; }
get() { curl -fsSL --retry 3 --max-time 1800 --proto '=https,file' --proto-redir '=https' -o "$2" "$1"; }
sig_ok() { openssl pkeyutl -verify -pubin -inkey "$PUBKEY" -rawin -in "$1" -sigfile "$2" >/dev/null 2>&1; }

key_urls() {
  case "$1" in
    torbrowser) echo https://openpgpkey.torproject.org/.well-known/openpgpkey/torproject.org/hu/kounek7zrdx745qydx6p59t9mqjpuhdf ;;
    feather)    echo https://raw.githubusercontent.com/feather-wallet/feather/master/utils/pubkeys/featherwallet.asc ;;
    electrum)   echo https://raw.githubusercontent.com/spesmilo/electrum/master/pubkeys/ThomasV.asc \
                     https://raw.githubusercontent.com/spesmilo/electrum/master/pubkeys/sombernight_releasekey.asc ;;
  esac
}

signed_by() { # <file> <sig> <primary fingerprint>
  local st; st=$(gpg --batch --status-fd 1 --verify "$2" "$1" 2>/dev/null) || return 1
  [ "$(awk '$2 == "GOODSIG"' <<<"$st" | wc -l | tr -d ' ')" = 1 ] || return 1
  [ "$(awk '$2 == "VALIDSIG" { print $NF }' <<<"$st")" = "$3" ]
}

entry() { # <app> <version>: download, verify, and write the app's lines to $T/<app>.new
  local a=$1 v=$2 old file url url2 sum k i want
  local -a fprs sigs
  old=$(pin "$a" version); file=$(pin "$a" file); url=$(pin "$a" url); url2=$(pin "$a" archive_url)
  file=${file//"$old"/$v}; url=${url//"$old"/$v}; url2=${url2//"$old"/$v}
  get "$url$file" "$T/$a.bin" || { echo "$a: download failed" >&2; return 1; }
  sum=$(shasum -a 256 "$T/$a.bin" | cut -d' ' -f1)
  if [ "$a" = simplex ]; then
    get "https://api.github.com/repos/simplex-chat/simplex-chat/releases/tags/v$v" "$T/$a.json" || return 1
    want=$(python3 -I -c 'import json,sys
print(next(x["digest"] for x in json.load(open(sys.argv[1]))["assets"] if x["name"] == sys.argv[2]))' "$T/$a.json" "$file") || return 1
    [ "$want" = "sha256:$sum" ] || { echo "$a: does not match GitHub's digest" >&2; return 1; }
  else
    i=0; for k in $(key_urls "$a"); do i=$((i + 1)); get "$k" "$T/$a.key$i" && gpg --batch --quiet --import "$T/$a.key$i" || return 1; done
    k=$(pin "$a" signer_fingerprint); read -ra fprs <<<"${k:-$(pin "$a" manifest_signer_primary)}"
    k=$(pin "$a" signature); k=${k//"$old"/$v}; read -ra sigs <<<"${k:-$file.asc}"
    [ "${#fprs[@]}" -gt 0 ] && [ "${#fprs[@]}" = "${#sigs[@]}" ] || { echo "$a: pin names no signer" >&2; return 1; }
    for i in "${!fprs[@]}"; do
      get "$url${sigs[$i]}" "$T/$a.sig" && signed_by "$T/$a.bin" "$T/$a.sig" "${fprs[$i]}" \
        || { echo "$a: ${sigs[$i]} is not a good signature by ${fprs[$i]}" >&2; return 1; }
    done
  fi
  { echo "$a.version=$v"; echo "$a.url=$url$file"
    [ -z "$url2" ] || [ "$url2" = "$url" ] || echo "$a.url2=$url2$file"
    echo "$a.sha256=$sum"; echo "$a.size=$(wc -c < "$T/$a.bin" | tr -d ' ')"; } > "$T/$a.new"
  rm -f "$T/$a.bin"
}

get "$LIVE/apps.txt" "$T/live.txt" && get "$LIVE/apps.txt.sig" "$T/live.sig" || die "could not read the live app list"
sig_ok "$T/live.txt" "$T/live.sig" && [ "$(kv "$T/live.txt" type)" = apps ] || die "the live app list does not verify"

failed=0; changed=0
for a in $APPS; do
  have=$(kv "$T/live.txt" "$a.version"); want=$(bash "$REPO/scripts/check-pins.sh" upstream "$a" || true)
  if ! [[ "$want" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then echo "$a: could not read the upstream version" >&2; failed=1
  elif [ "$have" = "$want" ]; then echo "$a $have: current"
  elif [ "$(printf '%s\n%s\n' "$have" "$want" | sort -V | tail -1)" = "$have" ]; then echo "$a: upstream lists $want, older than $have; kept" >&2
  elif entry "$a" "$want"; then echo "$a $have -> $want: verified"; changed=1
  else echo "$a $want: NOT verified, $have stays listed" >&2; failed=1; rm -f "$T/$a.new"; fi
done

now=$(date +%s)
[ "$(kv "$T/live.txt" expires)" -gt $((now + RENEW_DAYS * 86400)) ] || { echo "the list expires soon: renewing"; changed=1; }
[ "$changed" = 1 ] || { echo "nothing to publish"; exit "$failed"; }

{ echo "type=apps"; echo "issued=$now"; echo "expires=$((now + DAYS * 86400))"
  for a in $APPS; do if [ -f "$T/$a.new" ]; then cat "$T/$a.new"; else grep "^$a\." "$T/live.txt"; fi; done; } > "$T/apps.txt"

printf '%s\n' "${UPDATE_SIGNING_KEY:?}" > "$T/key"
bash "$HERE/sign.sh" "$T/key" "$T/apps.txt"; rm -f "$T/key"
sig_ok "$T/apps.txt" "$T/apps.txt.sig" || die "the new signature does not verify against the shipped public key"
cat "$T/apps.txt"
[ -z "${DRY_RUN:-}" ] || { echo "dry run: not uploaded"; exit "$failed"; }

export AWS_ACCESS_KEY_ID="${R2_ACCESS_KEY_ID:?}" AWS_SECRET_ACCESS_KEY="${R2_SECRET_ACCESS_KEY:?}" AWS_DEFAULT_REGION=auto
export AWS_REQUEST_CHECKSUM_CALCULATION=when_required AWS_RESPONSE_CHECKSUM_VALIDATION=when_required
put() { aws s3 cp --only-show-errors "$T/$1" "s3://${R2_BUCKET:?}/updates/$1" --endpoint-url "${R2_ENDPOINT:?}" --content-type "$2" --content-disposition attachment; }
put apps.txt "text/plain; charset=utf-8"; put apps.txt.sig application/octet-stream
for _ in 1 2 3 4 5; do
  get "$LIVE/apps.txt" "$T/check.txt" && get "$LIVE/apps.txt.sig" "$T/check.sig" \
    && cmp -s "$T/apps.txt" "$T/check.txt" && sig_ok "$T/check.txt" "$T/check.sig" && { echo "published"; exit "$failed"; }
  sleep 15
done
die "uploaded, but the live list is not the new one"

#!/usr/bin/env bash
# mas-submit-review.sh — poll an ASC build through processing, then submit
# the app version for review via the reviewSubmissions API.
#
# Why this exists: the classic appStoreVersionSubmissions endpoint is
# deprecated and answers 403 with a key that can only DELETE (observed
# 2026-11-06 on both iOS and macOS lanes). The reviewSubmissions flow
# (POST reviewSubmissions -> POST items -> PATCH submitted:true) is the
# supported replacement and only needs a normal API key.
#
# Usage:
#   mas-submit-review.sh --bundle-id gg.ai.ggcode --version 1.0.0 \
#     --platform MAC_OS --key-path ~/private_keys/AuthKey_X.p8 \
#     --key-id X --issuer Y [--max-wait 40] [--no-submit] [--beta-group ID]
#
# --beta-group: once the build is VALID, add it to that TestFlight group
# (POST betaGroups/ID/relationships/builds). Without this a freshly
# uploaded build stays internalBuildState=READY_FOR_BETA_TESTING and never
# shows up in TestFlight for install (2026-12-05: build 20261204205802 sat
# invisible for 5h until it was added by hand). Idempotent; runs even with
# --no-submit so the rehearsal distributes too.
# Env: none beyond the flags. Requires jq and openssl (present on GH
# macos runners).

set -euo pipefail

BUNDLE_ID="" VERSION="" BUILD_VERSION="" APP_ID_ARG="" PLATFORM="MAC_OS" KEY_PATH="" KEY_ID="" ISSUER="" BETA_GROUP=""
MAX_WAIT=40 NO_SUBMIT=0 API_BASE="https://api.appstoreconnect.apple.com"

while [[ $# -gt 0 ]]; do
  case "$1" in
    --bundle-id) BUNDLE_ID="$2"; shift 2;;
    --version) VERSION="$2"; shift 2;;
    --platform) PLATFORM="$2"; shift 2;;
    --key-path) KEY_PATH="$2"; shift 2;;
    --key-id) KEY_ID="$2"; shift 2;;
    --issuer) ISSUER="$2"; shift 2;;
    --max-wait) MAX_WAIT="$2"; shift 2;;
    --build) BUILD_VERSION="$2"; shift 2;;
    --app-id) APP_ID_ARG="$2"; shift 2;;
    --beta-group) BETA_GROUP="$2"; shift 2;;
    --no-submit) NO_SUBMIT=1; shift;;
    *) echo "unknown flag: $1" >&2; exit 2;;
  esac
done

[[ -n "$BUNDLE_ID" && -n "$VERSION" && -n "$KEY_PATH" && -n "$KEY_ID" && -n "$ISSUER" ]] || {
  echo "missing required flags" >&2; exit 2; }

# ---------- JWT (ES256, the only scheme ASC accepts for API keys) ----------
# Ported from ggcode's battle-tested mas-submit-review.sh (2026-11-15):
# our simplified version signed the JWT with the DER signature openssl emits
# verbatim - ES256 requires the RAW 64-byte r||s form, so ASC answered 401
# "credentials invalid" on EVERY call (run 43687464335: upload fine, first
# /v1/apps lookup dead 8s later; ggcode run 42224235910 proved the same
# failure and the fix). Mint a FRESH token per call: signing is a local
# sub-millisecond op, and per-call minting sidesteps the exp-mid-loop /
# subshell-refresh traps entirely (poll runs up to MAX_WAIT minutes).
b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }
# DER ECDSA-Signature (stdin) -> raw 64-byte r||s the JWT needs. Minimal DER
# walk: SEQUENCE { INTEGER r, INTEGER s } - strip tag/len, drop leading zero
# bytes, left-pad each integer to exactly 32 bytes.
der_to_raw() {
python3 -c '
import sys
der = sys.stdin.buffer.read()
def read_int(i):
    assert der[i] == 0x02, "expected INTEGER tag"
    ln = der[i+1]
    return der[i+2:i+2+ln].lstrip(b"\x00").rjust(32, b"\x00"), i + 2 + ln
i = 2
r, i = read_int(i)
s2, i = read_int(i)
sys.stdout.buffer.write(r + s2)
'
}
asc() { # asc METHOD PATH [JSON_BODY]
  local method="$1" path="$2" body="${3:-}" now hdr payload sig_input jwt resp http_code
  now=$(date +%s)
  hdr=$(printf '{"alg":"ES256","kid":"%s","typ":"JWT"}' "$KEY_ID" | b64url)
  # aud is REQUIRED (enforced since 2026): without it ASC answers 401 even
  # with a perfectly signed token (verified against api.appstoreconnect 2026-11-06).
  payload=$(printf '{"iss":"%s","iat":%d,"exp":%d,"aud":"appstoreconnect-v1"}' "$ISSUER" "$now" "$((now+1200))" | b64url)
  sig_input="${hdr}.${payload}"
  # DER bytes must NEVER pass through a shell variable - command substitution
  # strips NUL/newline bytes. Pipe openssl -> der_to_raw -> b64url.
  jwt="${sig_input}.$(printf '%s' "$sig_input" | openssl dgst -sha256 -sign "$KEY_PATH" -binary | der_to_raw | b64url)"
  # --retry: network drops / 5xx / 429 get up to 3 retries (curl only retries
  # transient classes, never plain 4xx; every ASC call here is idempotent).
  if [[ -n "$body" ]]; then
    resp=$(curl -sS --max-time 60 --retry 3 --retry-delay 2 --retry-max-time 30 -w '\n__HTTP__%{http_code}' -X "$method" "$API_BASE$path" \
      -H "Authorization: Bearer $jwt" -H "Content-Type: application/json" -d "$body")
  else
    resp=$(curl -sS --max-time 60 --retry 3 --retry-delay 2 --retry-max-time 30 -w '\n__HTTP__%{http_code}' "$API_BASE$path" -H "Authorization: Bearer $jwt")
  fi
  http_code="${resp##*__HTTP__}"
  resp="${resp%__HTTP__*}"
  printf '%s' "$http_code" > /tmp/asc-last-code
  if [[ "$http_code" != 2* ]]; then
    # Soft-warn + return the body: call sites decide (the poll loop treats a
    # body without processingState as not-yet-visible and keeps waiting).
    echo "::warning::ASC $method $path -> HTTP $http_code: $(echo "$resp" | head -c 300)" >&2
  fi
  printf '%s' "$resp"
}

# ---------- locate the app ----------
APP_JSON=$(asc GET "/v1/apps?filter%5BbundleId%5D=${BUNDLE_ID}")
APP_ID=$(echo "$APP_JSON" | jq -r '.data[0].id // empty')
if [[ -z "$APP_ID" ]]; then
  # Run 13 evidence: this failure was silent, and the fallback id pointed at a
  # nonexistent resource (build stayed VALID in TestFlight while poll said
  # last=none for 40 min). Always surface the raw response for diagnosis.
  echo "::warning::bundleId lookup returned no app; raw response: ${APP_JSON:0:400}"
fi
if [[ -z "$APP_ID" && -n "$APP_ID_ARG" ]]; then
  echo "::warning::falling back to --app-id ${APP_ID_ARG}"
  APP_ID="$APP_ID_ARG"
fi
[[ -n "$APP_ID" ]] || { echo "::error::no ASC app for bundleId ${BUNDLE_ID}: ${APP_JSON}" >&2; exit 1; }
echo "app id: ${APP_ID}"

# ---------- poll the build through processing ----------
# altool upload returns before Apple finishes processing; the build only
# becomes usable (and submittable) once processingState == VALID.
echo "polling build ${VERSION} for processing (max ${MAX_WAIT} min)..."
BUILD_ID=""
for i in $(seq 1 "$((MAX_WAIT*2))"); do
  # Poll keyed on the BUILD number (CFBundleVersion) when given - the short
  # version alone can match a stale build or none at all (#5139 invariant 1).
  if [[ -n "$BUILD_VERSION" ]]; then
    # /v1/apps/{id}/builds rejects filter[version] (PARAMETER_ERROR.ILLEGAL,
    # observed 2026-12-04): the relationship endpoint cannot filter on the
    # build number, so the poll below always saw "no build" and burned the
    # whole MAX_WAIT. The builds collection does accept it.
    B=$(asc GET "/v1/builds?filter%5Bapp%5D=${APP_ID}&filter%5Bversion%5D=${BUILD_VERSION}&sort=-uploadedDate&limit=1")
  else
    B=$(asc GET "/v1/apps/${APP_ID}/builds?sort=-uploadedDate&limit=1")
  fi
  STATE=$(echo "$B" | jq -r '.data[0].attributes.processingState // empty' 2>/dev/null)
  BUILD_ID=$(echo "$B" | jq -r '.data[0].id // empty' 2>/dev/null)
  case "$STATE" in
    VALID) echo "build ${BUILD_ID} processed (VALID) after ~$((i/2)) min"; break;;
    FAILED|INVALID) echo "::error::build processing failed: $(echo "$B" | jq -c '.data[0].attributes // .')" >&2; exit 1;;
    "") :;; # build not visible yet (upload still ingesting)
    *) echo "  state=${STATE}";;
  esac
  sleep 30
done
[[ "$STATE" == "VALID" ]] || { echo "::error::build not VALID after ${MAX_WAIT} min (last=${STATE:-none})" >&2; exit 1; }

# ---------- distribute to TestFlight (internal group) ----------
# A VALID build is NOT installable from TestFlight until it belongs to a
# beta group: buildBetaDetail.internalBuildState stays
# READY_FOR_BETA_TESTING (vs IN_BETA_TESTING) and the TestFlight app never
# lists it. Re-adding an already-assigned build answers 400/409 - fine.
if [[ -n "$BETA_GROUP" ]]; then
  BG=$(asc POST "/v1/betaGroups/${BETA_GROUP}/relationships/builds" '{"data":[{"type":"builds","id":"'"${BUILD_ID}"'"}]}')
  BG_CODE=$(cat /tmp/asc-last-code 2>/dev/null || echo 0)
  BBS=$(asc GET "/v1/builds/${BUILD_ID}/buildBetaDetail")
  IBS=$(echo "$BBS" | jq -r '.data.attributes.internalBuildState // empty' 2>/dev/null)
  case "$IBS" in
    IN_BETA_TESTING) echo "build ${BUILD_ID} distributed to TestFlight group ${BETA_GROUP} (internalBuildState=${IBS})";;
    *) echo "::warning::beta group ${BETA_GROUP} add -> HTTP ${BG_CODE}, internalBuildState=${IBS:-unknown}; add the build in App Store Connect if TestFlight does not list it" >&2;;
  esac
fi
[[ "$NO_SUBMIT" == "1" ]] && { echo "--no-submit: stopping after processing poll"; exit 0; }

# ---------- open/attach the review submission ----------
# A submission may already exist in PREPARE_FOR_SUBMISSION state (e.g. the
# metadata round created one); reuse it, else create.
RS=$(asc GET "/v1/reviewSubmissions?filter%5Bapp%5D=${APP_ID}&filter%5Bplatform%5D=${PLATFORM}&filter%5Bstate%5D=READY_FOR_REVIEW")
RS_ID=$(echo "$RS" | jq -r '.data[0].id // empty')
if [[ -z "$RS_ID" ]]; then
  RS=$(asc POST /v1/reviewSubmissions '{"data":{"type":"reviewSubmissions","attributes":{"platform":"'"${PLATFORM}"'"},"relationships":{"app":{"data":{"type":"apps","id":"'"${APP_ID}"'"}}}}}')
  RS_ID=$(echo "$RS" | jq -r '.data.id // empty')
fi
[[ -n "$RS_ID" ]] || { echo "::error::could not obtain reviewSubmission: ${RS}" >&2; exit 1; }
echo "reviewSubmission: ${RS_ID}"

# ---------- locate the appStoreVersion to submit ----------
# A version that App Review rejected stays REJECTED, or DEVELOPER_REJECTED when
# the developer pulled the submission, until a new submission is accepted, so a
# resubmission never matches PREPARE_FOR_SUBMISSION. Select the version by
# number and accept all three states.
if [[ -n "$VERSION" ]]; then
  AV=$(asc GET "/v1/apps/${APP_ID}/appStoreVersions?filter%5Bplatform%5D=${PLATFORM}&filter%5BversionString%5D=${VERSION}")
  AV_ID=$(echo "$AV" | jq -r '.data[] | select(.attributes.appStoreState=="PREPARE_FOR_SUBMISSION" or .attributes.appStoreState=="REJECTED" or .attributes.appStoreState=="DEVELOPER_REJECTED") | .id' | head -1)
else
  AV=$(asc GET "/v1/apps/${APP_ID}/appStoreVersions?filter%5BappStoreState%5D=PREPARE_FOR_SUBMISSION&filter%5Bplatform%5D=${PLATFORM}")
  AV_ID=$(echo "$AV" | jq -r '.data[0].id // empty')
fi
if [[ -z "$AV_ID" ]]; then
  # A version already in review means nothing to submit - that is the EXPECTED
  # conflict class, not a defect. Emit a uniquely greppable line so acceptance
  # logic never conflates it with a real failure (#5139 invariant 2).
  INREVIEW=$(asc GET "/v1/apps/${APP_ID}/appStoreVersions?filter%5BappStoreState%5D=WAITING_FOR_REVIEW&filter%5Bplatform%5D=${PLATFORM}")
  if [[ "$(echo "$INREVIEW" | jq -r '.data | length')" -gt 0 ]]; then
    echo "EXPECTED_CONFLICT_ALREADY_IN_REVIEW: version $(echo "$INREVIEW" | jq -r '.data[0].attributes.versionString') is WAITING_FOR_REVIEW - nothing to submit"
    exit 0
  fi
  echo "::error::no PREPARE_FOR_SUBMISSION version and none in review: ${AV}" >&2; exit 1
fi

# ---------- point the version at the verified build ----------
# A rejected/resubmitted version keeps the build that was selected when it was
# last submitted (observed 2026-12-05: 0.1.4/MAC_OS sat on DEVELOPER_REJECTED
# with the crashing build 20261204102057 still selected). Attaching the version
# without re-pointing it would send THAT build to review again, so select the
# build this script just validated before touching the submission.
CUR_BUILD=$(asc GET "/v1/appStoreVersions/${AV_ID}/build" | jq -r '.data.id // empty' 2>/dev/null)
if [[ "${CUR_BUILD}" != "${BUILD_ID}" ]]; then
  echo "selecting build ${BUILD_VERSION} (${BUILD_ID}) on version ${VERSION} (was: ${CUR_BUILD:-none})"
  SEL=$(asc PATCH "/v1/appStoreVersions/${AV_ID}" '{"data":{"type":"appStoreVersions","id":"'"${AV_ID}"'","relationships":{"build":{"data":{"type":"builds","id":"'"${BUILD_ID}"'"}}}}}')
  echo "$SEL" | jq -e '.data.id' >/dev/null 2>&1 || { echo "::error::could not select build ${BUILD_VERSION} on version ${VERSION}: $(echo "$SEL" | head -c 400)" >&2; exit 1; }
else
  echo "version ${VERSION} already selects build ${BUILD_VERSION} (${BUILD_ID})"
fi

# ---------- attach + submit ----------
# Items are created through the reviewSubmissionItems collection (the
# /reviewSubmissions/{id}/items path answers 405), and a version that is still
# attached to an earlier submission has to be released by canceling that one
# first (ITEM_PART_OF_ANOTHER_SUBMISSION).
attach_item() {
  asc POST /v1/reviewSubmissionItems \
    '{"data":{"type":"reviewSubmissionItems","relationships":{"reviewSubmission":{"data":{"type":"reviewSubmissions","id":"'"${RS_ID}"'"}},"appStoreVersion":{"data":{"type":"appStoreVersions","id":"'"${AV_ID}"'"}}}}}'
}
ATTACH=$(attach_item) || true
if echo "$ATTACH" | jq -e '.errors[]? | select(.code=="STATE_ERROR.ENTITY_STATE_INVALID")' >/dev/null 2>&1; then
  OTHER=$(echo "$ATTACH" | grep -oE 'another reviewSubmission with id [0-9a-fA-F-]{36}' | awk '{print $NF}')
  if [[ -n "${OTHER}" && "${OTHER}" != "${RS_ID}" ]]; then
    echo "version held by stale submission ${OTHER}: canceling it"
    asc PATCH "/v1/reviewSubmissions/${OTHER}" '{"data":{"type":"reviewSubmissions","id":"'"${OTHER}"'","attributes":{"canceled":true}}}' > /dev/null || true
    for _ in $(seq 1 20); do
      OST=$(asc GET "/v1/reviewSubmissions/${OTHER}" | jq -r '.data.attributes.state // empty')
      [[ "${OST}" == "CANCELED" || "${OST}" == "COMPLETE" ]] && break
      sleep 10
    done
    ATTACH=$(attach_item) || true
  fi
fi
echo "$ATTACH" | jq -e '.data.id' >/dev/null 2>&1 || echo "::warning::item attach returned: $(echo "$ATTACH" | head -c 300)" >&2
RES=$(asc PATCH "/v1/reviewSubmissions/${RS_ID}" '{"data":{"type":"reviewSubmissions","id":"'"${RS_ID}"'","attributes":{"submitted":true}}}')
ST=$(echo "$RES" | jq -r '.data.attributes.state // empty')
case "$ST" in
  WAITING_FOR_REVIEW) echo "submitted: version ${VERSION} is now WAITING_FOR_REVIEW";;
  *) echo "::warning::submit patch returned state=${ST:-none}: $(echo "$RES" | head -c 400)"; exit 1;;
esac

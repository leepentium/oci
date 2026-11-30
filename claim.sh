#!/usr/bin/env bash
# OCI A1.Flex claimer for GitHub Actions (single attempt per run).
set -uo pipefail

HOST="iaas.${REGION}.oraclecloud.com"
KEYID="${TENANCY_OCID}/${USER_OCID}/${FINGERPRINT}"
RESP=$(mktemp)

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

signed_call() {   # $1 method, $2 target, $3 body
  local method="$1" target="$2" body="$3"
  local lmethod body_len body_sha date_hdr sign_str sig auth code
  lmethod=$(printf '%s' "$method" | tr '[:upper:]' '[:lower:]')
  body_len=$(printf '%s' "$body" | wc -c | tr -d ' ')
  date_hdr=$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S GMT')
  if [ -n "$body" ]; then
    body_sha=$(printf '%s' "$body" | openssl dgst -sha256 -binary | openssl base64 -A)
    sign_str="date: ${date_hdr}
(request-target): ${lmethod} ${target}
host: ${HOST}
content-length: ${body_len}
content-type: application/json
x-content-sha256: ${body_sha}"
    sig=$(printf '%s' "$sign_str" | openssl dgst -sha256 -sign "$KEY_FILE" | openssl base64 -A)
    auth="Signature version=\"1\",keyId=\"${KEYID}\",algorithm=\"rsa-sha256\",headers=\"date (request-target) host content-length content-type x-content-sha256\",signature=\"${sig}\""
    code=$(curl -sS --max-time 30 -o "$RESP" -w '%{http_code}' -X "$method" "https://${HOST}${target}" \
      -H "date: ${date_hdr}" -H "host: ${HOST}" -H "content-length: ${body_len}" \
      -H "content-type: application/json" -H "x-content-sha256: ${body_sha}" \
      -H "authorization: ${auth}" --data-binary "$body") || code="000"
  else
    sign_str="date: ${date_hdr}
(request-target): ${lmethod} ${target}
host: ${HOST}"
    sig=$(printf '%s' "$sign_str" | openssl dgst -sha256 -sign "$KEY_FILE" | openssl base64 -A)
    auth="Signature version=\"1\",keyId=\"${KEYID}\",algorithm=\"rsa-sha256\",headers=\"date (request-target) host\",signature=\"${sig}\""
    code=$(curl -sS --max-time 30 -o "$RESP" -w '%{http_code}' -X "$method" "https://${HOST}${target}" \
      -H "date: ${date_hdr}" -H "host: ${HOST}" -H "authorization: ${auth}") || code="000"
  fi
  printf '%s' "$code"
}

# --- guard: already exists? ---
code=$(signed_call GET "/20160918/instances?compartmentId=${COMPARTMENT_OCID}&limit=100" "")
if [ "$code" = "200" ]; then
  have=$(jq -r --arg n "$DISPLAY_NAME" '.[] | select(.displayName==$n and .lifecycleState!="TERMINATED") | .id' "$RESP" | head -1)
  if [ -n "$have" ]; then
    log "ALREADY_EXISTS instance=$have -- nothing to do"
    echo "::notice::Instance already exists: $have"
    exit 0
  fi
fi

payload=$(jq -n \
  --arg ad "$AD" --arg comp "$COMPARTMENT_OCID" --arg name "$DISPLAY_NAME" \
  --arg ssh "$SSH_PUBKEY" --arg img "$IMAGE_OCID" --arg subnet "$SUBNET_OCID" \
  --argjson ocpus "$OCPUS" --argjson mem "$MEM_GB" --arg ipv6 "${IPV6_CIDR:-}" \
  '{availabilityDomain:$ad, compartmentId:$comp, displayName:$name,
    shape:"VM.Standard.A1.Flex", shapeConfig:{ocpus:$ocpus, memoryInGBs:$mem},
    metadata:{ssh_authorized_keys:$ssh}, imageId:$img,
    createVnicDetails:({subnetId:$subnet, assignPublicIp:true, assignPrivateDnsRecord:true}
      + (if $ipv6 != "" then {assignIpv6Ip:true, ipv6AddressIpv6SubnetCidrPairDetails:[{ipv6SubnetCidr:$ipv6}]} else {} end)),
    instanceOptions:{areLegacyImdsEndpointsDisabled:true},
    isPvEncryptionInTransitEnabled:true,
    availabilityConfig:{recoveryAction:"RESTORE_INSTANCE"}}')

code=$(signed_call POST "/20160918/instances" "$payload")
msg=$(jq -r '.message // empty' "$RESP" 2>/dev/null)
iid=$(jq -r '.id // empty' "$RESP" 2>/dev/null)

case "$code" in
  200|201|202)
    log "SUCCESS instance=$iid"
    echo "::notice::Instance created: $iid"
    exit 0 ;;
  429) log "RETRY rate_limited"
       echo "::warning::Rate limited by OCI"
       exit 0 ;;
  500|502|503)
    if printf '%s' "$msg" | grep -qiE 'out of host capacity|outofcapacity'; then
      log "RETRY no_capacity"; echo "::notice::No capacity yet"
      exit 0
    fi
    log "RETRY server_error $msg"; echo "::warning::$msg"; exit 0 ;;
  401|403|404) log "FATAL auth http=$code $msg"; echo "::error::Auth failed: $msg"; exit 1 ;;
  400)
    if printf '%s' "$msg" | grep -qiE 'limitexceeded|quota'; then
      log "FATAL quota $msg"; echo "::error::Quota exceeded: $msg"; exit 1
    fi
    log "FATAL invalid $msg"; echo "::error::Invalid request: $msg"; exit 1 ;;
  *) log "RETRY unexpected http=$code $msg"; echo "::warning::unexpected $code $msg"; exit 0 ;;
esac

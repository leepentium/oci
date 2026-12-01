#!/usr/bin/env bash
# OCI A1.Flex claimer -- loops inside one job so unreliable cron cadence doesn't matter.
set -uo pipefail

HOST="iaas.${REGION}.oraclecloud.com"
KEYID="${TENANCY_OCID}/${USER_OCID}/${FINGERPRINT}"
RESP=$(mktemp)
LOOP_MINUTES="${LOOP_MINUTES:-345}"      # 5h45m, under GitHub's 6h job limit
INTERVAL_SECONDS="${INTERVAL_SECONDS:-180}"
JITTER_SECONDS="${JITTER_SECONDS:-45}"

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

exists_already() {
  local code id
  code=$(signed_call GET "/20160918/instances?compartmentId=${COMPARTMENT_OCID}&limit=100" "")
  [ "$code" = "200" ] || return 1
  id=$(jq -r --arg n "$DISPLAY_NAME" '.[] | select(.displayName==$n and .lifecycleState!="TERMINATED") | .id' "$RESP" | head -1)
  [ -n "$id" ] && { log "ALREADY_EXISTS $id"; echo "$id"; return 0; }
  return 1
}

attempt() {   # 0=claimed 1=fatal 2=retry
  local code msg iid
  code=$(signed_call POST "/20160918/instances" "$payload")
  msg=$(jq -r '.message // empty' "$RESP" 2>/dev/null)
  iid=$(jq -r '.id // empty' "$RESP" 2>/dev/null)
  case "$code" in
    200|201|202) log "SUCCESS instance=$iid"; echo "::notice::Instance created: $iid"; return 0 ;;
    429) log "RETRY rate_limited"; return 2 ;;
    500|502|503)
      if printf '%s' "$msg" | grep -qiE 'out of host capacity|outofcapacity'; then
        log "RETRY no_capacity"
      else
        log "RETRY server_error $msg"
      fi
      return 2 ;;
    401|403|404) log "FATAL auth http=$code $msg"; echo "::error::Auth failed: $msg"; return 1 ;;
    400)
      if printf '%s' "$msg" | grep -qiE 'limitexceeded|quota'; then
        log "FATAL quota $msg"; echo "::error::Quota exceeded: $msg"
      else
        log "FATAL invalid $msg"; echo "::error::Invalid request: $msg"
      fi
      return 1 ;;
    *) log "RETRY unexpected http=$code $msg"; return 2 ;;
  esac
}

if exists_already >/dev/null; then
  echo "::notice::Instance already exists, nothing to do"
  exit 0
fi

DEADLINE=$(( $(date +%s) + LOOP_MINUTES * 60 ))
n=0
log "START loop=${LOOP_MINUTES}min interval=${INTERVAL_SECONDS}s"
while [ "$(date +%s)" -lt "$DEADLINE" ]; do
  n=$((n + 1))
  attempt
  rc=$?
  case "$rc" in
    0) log "DONE after $n attempt(s)"; exit 0 ;;
    1) exit 1 ;;
  esac
  # rate limit: back off harder
  if [ "$rc" = 2 ]; then :; fi
  if [ "$(date +%s)" -ge "$DEADLINE" ]; then break; fi
  sleep $(( INTERVAL_SECONDS + RANDOM % JITTER_SECONDS + 1 ))
done
log "EXIT window elapsed after $n attempt(s)"
echo "::notice::Window elapsed after $n attempts without capacity"
exit 0

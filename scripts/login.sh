#!/usr/bin/env bash
# 登入並印出 access token。
# 用法：./scripts/login.sh [userId] [password]   預設 alice / test1234
# 密碼會先以 key/password_public.key RSA 加密，放在 Authorization: JWT <密文>。
set -euo pipefail

cd "$(dirname "$0")/.."

USER_ID="${1:-alice}"
PASSWORD="${2:-test1234}"
BASE_URL="${BASE_URL:-http://localhost:8591}"

if [[ ! -f key/password_public.key ]]; then
  echo "找不到 key/password_public.key，請先執行 ./scripts/gen-keys.sh" >&2
  exit 1
fi

ENCRYPTED=$(printf '%s' "$PASSWORD" \
  | openssl pkeyutl -encrypt -pubin -inkey key/password_public.key \
  | openssl base64 -A)

RESPONSE=$(curl -sS -X POST "$BASE_URL/login/create_token" \
  -H "Authorization: JWT $ENCRYPTED" \
  -H "Content-Type: application/json" \
  -d "{\"userId\":\"$USER_ID\"}") || {
  echo "連不到 $BASE_URL，app 是否已啟動？" >&2
  exit 1
}

TOKEN=$(printf '%s' "$RESPONSE" | sed -n 's/.*"accessToken":"\([^"]*\)".*/\1/p')
if [[ -z "$TOKEN" ]]; then
  echo "登入失敗：$RESPONSE" >&2
  exit 1
fi
echo "$TOKEN"

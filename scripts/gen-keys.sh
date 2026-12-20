#!/usr/bin/env bash
# 產生 app 需要的 RSA 金鑰到 ./key/（JWT 簽章 + 登入密碼加密）。
# app 只讀 PKCS#8，所以用 genpkey（openssl genrsa 在 LibreSSL 上會產出 PKCS#1）。
# 四個金鑰都在就跳過，加 -f 強制重新產生（已發出的 token 會失效）。
set -euo pipefail

cd "$(dirname "$0")/.."

if [[ -f key/private_key.pem && -f key/public_key.pem \
   && -f key/password_private.key && -f key/password_public.key \
   && "${1:-}" != "-f" ]]; then
  echo "key/ 已有金鑰，略過（加 -f 重新產生）"
  exit 0
fi

mkdir -p key
# genpkey 會在 stderr 印進度點：成功時丟掉，失敗時才印出
if ! out=$(openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out key/private_key.pem 2>&1); then
  echo "$out" >&2; exit 1
fi
openssl pkey -in key/private_key.pem -pubout -out key/public_key.pem
if ! out=$(openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out key/password_private.key 2>&1); then
  echo "$out" >&2; exit 1
fi
openssl pkey -in key/password_private.key -pubout -out key/password_public.key

echo "已產生金鑰於 key/"

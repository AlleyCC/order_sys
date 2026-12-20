# PayPool — 團購訂單管理系統

> 以 Java 25 + Spring Boot 3.5 打造的團購 / 合資訂單平台：多人開團下單、到時自動結算、儲值、跨實例即時通知與 RBAC 動態授權。

[![CI](https://github.com/AlleyCC/order_sys/actions/workflows/ci.yml/badge.svg)](https://github.com/AlleyCC/order_sys/actions/workflows/ci.yml)
![Java](https://img.shields.io/badge/Java-25-orange)
![Spring Boot](https://img.shields.io/badge/Spring%20Boot-3.5.13-brightgreen)
![MySQL](https://img.shields.io/badge/MySQL-8.0-4479A1)
![Redis](https://img.shields.io/badge/Redis-7-DC382D)

---

## 架構概覽

```
          ┌─────────────────────────────────────────┐
          │         Client (Web / Mobile)           │
          └────┬────────────────────────┬───────────┘
               │ HTTP + JWT             │ WebSocket (STOMP / SockJS)
               ▼                        ▼
 ┌──────────────────────────────────────────────────────────────┐
 │              Spring Boot 3.5  (port 8591)                    │
 │                                                              │
 │   JwtAuthenticationFilter ─▶ DynamicAuthorizationManager     │
 │            ─▶ Controller ─▶ Service ─▶ Mapper                │
 │                   │                                          │
 │              @Around AOP                                     │
 │              (access log)                                    │
 │                                                              │
 │        ┌──────────┬─────────────┬──────────────┐             │
 │        ▼          ▼             ▼              ▼             │
 │     Mapper    TokenRedis    RedisSettle    NotificationPub   │
 │    (MyBatis)   Service        Queue          (Pub/Sub)       │
 │        │          │             │               │            │
 └────────┼──────────┼─────────────┼───────────────┼────────────┘
          │          │             │               │
          ▼          ▼             ▼               ▼
      ┌───────┐  ┌───────┐   ┌───────────┐   ┌──────────┐
      │ MySQL │  │ Redis │   │ Scheduler │   │ WS Relay │
      │  8.0  │  │   7   │   │ (consumer)│   │ → client │
      └───────┘  └───────┘   └───────────┘   └──────────┘
```

- **認證**：JWT 只帶身分（`sub` + `jti`），token 狀態存 Redis（見決策 #1）
- **授權**：`DynamicAuthorizationManager` 每次請求依「使用者 → 角色 → 資源」判斷，改角色立即生效
- **登入限流**：Redisson RateLimiter 依 IP / 帳號+IP / 帳號 三層限流
- **結算**：Redis delay queue，多實例安全消費（見決策 #2、#3）
- **通知**：與結算同交易寫入收件匣，再經 Redis Pub/Sub 推送到對應實例的 WebSocket
- **儲值**：`PayChannel` 抽象對接付款通道，callback 遺失時主動查單補入帳

---

## Quick Start

**需要**：JDK 25、Docker、OpenSSL

```bash
# 1) 產生 RSA 金鑰到 key/（JWT 簽章 + 登入密碼加密）
./scripts/gen-keys.sh

# 2) 啟動依賴（MySQL 3307 + Redis 6379）
docker compose up -d

# 3) 編譯並執行（Flyway migration 會在啟動時自動執行）
./mvnw package -DskipTests
java -jar target/orderSystem-0.0.1-SNAPSHOT.jar
```

**測試帳號**（密碼皆為 `test1234`）：`admin`（SUPER_ADMIN）、`alice` / `bob` / `charlie`（一般使用者）

```bash
./scripts/login.sh alice      # 另開終端機執行；印出 access token（密碼需 RSA 加密，腳本代勞）
```

> 登入有限流：同一 IP 每分鐘超過 5 次，或同帳號同 IP 15 分鐘內失敗 5 次，都會回 401「帳密錯誤」，並非密碼錯誤。

開 **Swagger UI**：<http://localhost:8591/swagger-ui.html>，按右上「Authorize」貼上 token 即可測試受保護的端點。

---

## 訂單狀態

```mermaid
stateDiagram-v2
    [*] --> OPEN : 建立訂單

    OPEN --> CANCELLED : 團主 / 客服 / 超管取消
    OPEN --> CLOSED : deadline 到達<br/>delay queue 觸發

    CLOSED --> SETTLED : 全員餘額足夠
    CLOSED --> FAILED : 有人餘額不足
    CLOSED --> CANCELLED : 團主 / 客服 / 超管取消

    FAILED --> SETTLED : pay_order 重試<br/>（團主 / 客服 / 超管）
```

---

## 技術決策

> 三個最能說故事的決策。完整演進紀錄可見 `openspec/changes/archive/`。

### 1. Token 從 DB 遷到 Redis

- **問題**：Refresh token 原本存 `refresh_tokens` 資料表，每個請求都要驗 token，高頻讀取壓垮 DB；登出撤銷也需要寫 DB。
- **選擇**：Access token 黑名單 + Refresh token session 全部搬到 Redis，Key 帶 TTL 自動過期。
- **為何**：token 本質是短期快取資料而非事實資料；Redis 原生支援 `EXPIRE`，讀寫延遲遠低於 MySQL。

### 2. 結算隊列：in-memory `DelayQueue` → Redis delay queue

- **問題**：Java `DelayQueue` 單機可行，但多實例部署時同一筆訂單會被重複處理，且重啟會遺失隊列。
- **選擇**：Redis ZSET（score = 觸發時間），以 Lua 腳本原子地把到期訂單搬進 processing 並掛上 60 秒租約；完成才 `ack`，失敗指數退避重排，實例當機時租約到期自動回收。
- **為何**：延遲觸發 + 跨實例不重疊 + 持久化，ZSET 一次滿足；租約補上「認領後當機」的情境，達成 at-least-once；重複執行的安全性由 #3 保證。

### 3. 結算扣款：用條件式 UPDATE 取代鎖

- **問題**：at-least-once 的隊列代表同一張單可能被結算兩次（租約到期被接手、或自動結算與手動 `pay_order` 同時觸發）。若「先讀狀態、再決定扣不扣」，兩邊都會讀到 `CLOSED` 而各扣一次。
- **選擇**：扣款交易第一步以條件式 UPDATE 搶下訂單狀態，只有 `affected = 1` 的一方能往下扣；每人扣款再以 CAS `WHERE balance >= ?` 防止扣成負數。有人餘額不足時試完所有人才整筆回滾，一次列出所有不足者。
- **為何**：狀態轉換本身就是鎖，單一 SQL 即具原子性，不需另外引入分散式鎖與其逾時問題；搶輸的一方立即得到結果（409 / 視為已完成）而不是排隊等鎖。與 #2 合起來就是「至少執行一次 + 冪等扣款 = 只扣一次」。

```mermaid
flowchart TD
    A[payOrder] --> S[搶狀態<br/>UPDATE orders SET status = SETTLED<br/>WHERE status IN CLOSED, FAILED]
    S -->|affected = 0| X[409 已被他人結算]
    S -->|affected = 1| D[逐人 CAS 扣款<br/>UPDATE users SET balance = balance - ?<br/>WHERE user_id = ? AND balance >= ?]
    D -->|全員成功| OK[COMMIT → SETTLED<br/>寫入通知]
    D -->|有人不足| R[整筆 ROLLBACK<br/>另起交易轉 FAILED<br/>一次列出所有不足者]
```

---

## 資料模型

- **RBAC**：使用者與角色、角色與資源皆為多對多，權限對照存在 DB、快取於 Redis，可於執行期調整。
- **儲值入帳只發生一次**：條件式更新儲值單狀態搶單，`transactions.recharge_id` 的 UNIQUE 約束為第二道防線。

欄位定義見 [`docs/SPEC.md`](docs/SPEC.md) 第 4 章。

---

## API 概覽

完整規格、商業規則與錯誤碼見 [`docs/SPEC.md`](docs/SPEC.md)。

| 模組 | 端點 | 權限 |
|---|---|---|
| 認證 | `/login/create_token`、`/auth/refresh`、`/login/logout` | 公開 |
| 訂單 | `/order/*`（開團、下單、取消、結算、查詢） | 登入即可；取消、結算、刪除他人品項限團主 / 客服 / 超管 |
| 使用者 | `/user/*`（交易紀錄、通知） | 登入即可 |
| 儲值 | `/user/create_recharge_order`、`/pay/notify/mock` | 登入即可 / callback 公開 |
| 分類 | `/category/*` | 查詢登入即可；寫入限 `ADMIN_STAFF` |
| 後台訂單 | `/admin/orders/*` | `CUSTOMER_SERVICE` |
| 後台交易 | `/admin/transactions/*` | `ACCOUNTANT` |
| RBAC 管理 | `/admin/rbac/*` | `SUPER_ADMIN` |

---

## 測試

```bash
./mvnw test                        # 全部測試（含 Testcontainers）
./mvnw test -Dtest=ClassName       # 單一 class
```

需先啟動 Docker 並執行 `./scripts/gen-keys.sh`（測試也讀 `key/`）。採 **TDD** 開發；Controller / Mapper 整合測試以 Testcontainers 跑真實 MySQL + Redis，Service 以 JUnit 5 + Mockito 單元測試。

---

## 相關文件

- [`docs/SPEC.md`](docs/SPEC.md) — 完整 API 規格、DB schema、商業規則
- [`openspec/`](openspec/) — Change proposals / designs / specs
- [`CLAUDE.md`](CLAUDE.md) — 開發者操作指令（Flyway、DB reset 等）

## 作者

[@AlleyCC](https://github.com/AlleyCC)

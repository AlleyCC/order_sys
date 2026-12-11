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

- **Controller** 透過 `@Around` AOP 統一記錄 access log（`ApiAccessLogAspect`）
- **Token**（access blacklist + refresh session）存 Redis，走純 JWT 驗簽不查 DB；JWT 只帶身分（`sub` + `jti`），不帶角色
- **授權** 由 `DynamicAuthorizationManager` 每次請求依「使用者 → 角色 → 資源（URL + HTTP method）」判斷，對照表快取在 Redis（`rbac:*`）
- **登入限流** 以 Redisson RateLimiter 依 來源 IP / 帳號+IP / 帳號 三層限流（`LoginRateLimiter`）
- **結算隊列** 走 Redis delay queue + 租約，`RedisSettlementConsumer` 跨實例消費
- **通知** 先寫入 `notifications` 收件匣（與結算同交易），再透過 Redis Pub/Sub 廣播，`RedisWebSocketRelay` 推送到對應 WS session
- **儲值** 透過 `PayChannel` 抽象對接付款通道，callback 遺失時由 `RechargeJobs` 主動查單補入帳

---

## 技術決策

> 三個最能說故事的決策。完整演進紀錄可見 `openspec/changes/archive/`。

### 1. Token 從 DB 遷到 Redis

- **問題**：Refresh token 原本存 `refresh_tokens` 資料表，每個 API 請求都會驗 access token，高頻讀取壓垮 DB；且 access token 撤銷（登出）需要 DB 寫入。
- **選擇**：Access token 黑名單 + Refresh token session 全部搬到 Redis，Key 帶 TTL 自動過期。
- **為何**：Redis 天生支援 `EXPIRE`、讀寫延遲遠低於 MySQL；token 本質是短期快取資料而非事實資料。

### 2. 結算隊列：in-memory `DelayQueue` → Redis delay queue

- **問題**：原先以 Java `DelayQueue` 實作自動結算觸發，單機可行，但多實例部署時同一筆訂單會被多個 consumer 同時處理，且程式重啟會遺失隊列內容。
- **選擇**：改用 Redis ZSET（score = 觸發時間）。多實例以 Lua 腳本原子地「查出到期訂單 → 搬進 processing ZSET 並記下租約到期時間（60s）」，各實例認領到的訂單不重疊；結算完成 `ack`、拋例外則依 1s → 2s → 4s → 8s → 16s 退避重新排入；實例當機時租約到期的訂單會被回收重試，重試用完的進入 abandoned 集合，若訂單仍為 OPEN / CLOSED，則通知團主與所有 `SUPER_ADMIN` / `CUSTOMER_SERVICE` 人工處理。
- **為何**：延遲觸發 + 跨實例一致 + 持久化，Redis ZSET 正好滿足這三項；租約則補上「搶到任務後當機」時的回收，比單純 `ZPOPMIN` 多了 at-least-once 保證。

### 3. Access log 用 AOP 而不是 `@ControllerAdvice`

- **問題**：要記錄每個 API 的 method、URI、userId、參數（敏感欄位遮罩）與耗時，`@ControllerAdvice` 只有 `@ExceptionHandler` / `ResponseBodyAdvice`，沒有 `@Around` 語義，取不到「方法進入 → 方法結束」的耗時差。
- **選擇**：寫 `ApiAccessLogAspect` 以 `@Around` 切入 Controller 層，以 `System.currentTimeMillis()` 量測前後差，成功記 `[API]`、例外記 `[API-ERROR]`。
- **為何**：AOP 的 `@Around` 才能同時拿到方法執行前後的 timestamp；未來要擴到 Service 層也是同一個切面。

---

## Quick Start

```bash
# 1) 啟動依賴（MySQL 3307 + Redis 6379）
docker compose up -d

# 2) 編譯（Flyway migration 會在啟動時自動執行）
./mvnw package -DskipTests

# 3) 執行
java -jar target/orderSystem-0.0.1-SNAPSHOT.jar
```

啟動後可直接瀏覽 **Swagger UI**：<http://localhost:8591/swagger-ui.html>

> RSA key 需放置於 `./key/` 目錄（`private_key.pem`、`public_key.pem`、`password_private.key`、`password_public.key`）。CI 以 `openssl` 臨時生成；本機請自行產生。

---

## API 文件

- **Swagger UI**：`/swagger-ui.html` — 啟動後可直接互動；右上「Authorize」按鈕貼入 access token 後可測受保護端點
- **OpenAPI JSON**：`/v3/api-docs`
- **完整規格書**：[`docs/SPEC.md`](docs/SPEC.md) — 包含商業邏輯與錯誤碼定義

| 模組 | 端點 | 權限 |
|---|---|---|
| 認證 | `/login/create_token`、`/auth/refresh`、`/login/logout` | 公開（logout 以 body 的 refreshToken + 選填 Bearer token 撤銷） |
| 訂單 | `/order/get_all_shops`、`get_all_orders`、`get_order_detail`、`get_user_account`、`create_order`、`create_user_order`、`delete_user_order`、`cancel_order`、`pay_order` | 登入即可（取消、手動結算 `pay_order`、刪除他人品項限團主、客服、超管） |
| 使用者 | `/user/get_user_transaction_record`、`get_unread_notifications`、`read_notification` | 登入即可 |
| 儲值 | `/user/create_recharge_order`、`/user/get_recharge_order`、`/pay/notify/mock`（通道 callback） | 登入即可 / callback 公開 |
| 分類 | `/category/get_categories`、`create_category`、`update_category`、`delete_category` | 查詢登入即可；寫入限 `ADMIN_STAFF` |
| 後台訂單 | `/admin/orders/get_all_orders`、`get_order_detail` | `CUSTOMER_SERVICE` |
| 後台交易 | `/admin/transactions/*`（交易紀錄、儲值單查詢、人工對單 `sync_recharge_order`） | `ACCOUNTANT` |
| RBAC 管理 | `/admin/rbac/get_roles`、`get_resources`、`get_role_resources`、`update_role_resources`、`update_user_roles` | `SUPER_ADMIN` |

---

## API 示例

### 登入並取得 token

```bash
# Authorization header 需帶 RSA 加密後的密碼（client-side 加密後 Base64）
curl -X POST http://localhost:8591/login/create_token \
  -H "Authorization: JWT <RSA_ENCRYPTED_PASSWORD_BASE64>" \
  -H "Content-Type: application/json" \
  -d '{"userId": "alley"}'
```

Response:
```json
{
  "accessToken":  "eyJhbGciOiJSUzI1NiJ9.eyJqdGkiOiI3ZjNjMmExZSIsInN1YiI6ImFsbGV5Iiw...",
  "refreshToken": "550e8400-e29b-41d4-a716-446655440000",
  "expiresIn":    900
}
```

> Access token 只帶 `sub`（userId）與 `jti`，**不含角色**；權限由伺服器每次請求查 RBAC 對照決定，改角色立即生效不必重新登入。
> **登入限流**：每一次登入嘗試（不論成敗）都會在驗密碼前計次，三層任一超過即拒絕，預設為 IP 5 次/分、帳號+IP 5 次/15 分、帳號 20 次/時（`app.login-limit.*` 可調）。登入成功只會清除「帳號+IP」計數並將該 IP 記為信任 IP（30 天內略過帳號層檢查），IP 層不會清除。被限流時回 **401「帳密錯誤」**（與密碼錯誤相同，不是 429）。

### 建立團購訂單（需認證）

```bash
curl -X POST http://localhost:8591/order/create_order \
  -H "Authorization: Bearer <ACCESS_TOKEN>" \
  -H "Content-Type: application/json" \
  -d '{
        "storeId":   "store-001",
        "orderName": "週五下午茶",
        "deadline":  "2026-04-13 17:00:00"
      }'
```

Response（201）:
```json
{ "orderId": "b1a2c3d4-e5f6-7890-abcd-ef1234567890", "storeId": "store-001" }
```

> `deadline` 格式為 `yyyy-MM-dd HH:mm:ss`（非 ISO-8601 的 `T` 分隔）。

### 加入團購下單（支援冪等重送）

```bash
curl -X POST http://localhost:8591/order/create_user_order \
  -H "Authorization: Bearer <ACCESS_TOKEN>" \
  -H "Idempotency-Key: 3f1e9c2a-7b44-4d0e-9a51-6c2d8e0f1a23" \
  -H "Content-Type: application/json" \
  -d '{ "orderId": "b1a2c3d4-e5f6-7890-abcd-ef1234567890", "menuId": 1, "quantity": 2 }'
```

Response（201）:
```json
{ "message": "下單成功", "itemId": 42 }
```

> 同一使用者以相同 `Idempotency-Key` 重送時不會重複寫入，回傳與第一次相同的 body，並帶 `Idempotent-Replayed: true` header。Key 選填，保留 24 小時，過期的由 `IdempotencyKeyCleanupJob` 每小時分批清理。

### 儲值

```bash
curl -X POST http://localhost:8591/user/create_recharge_order \
  -H "Authorization: Bearer <ACCESS_TOKEN>" \
  -H "Content-Type: application/json" \
  -d '{ "amount": 500 }'
```

回傳儲值單（`rechargeId`、`status=WAITING`、`expireAt`、`payInfo`），付款完成後，通道 callback（`/pay/notify/mock`）只當作「去查單」的觸發——內容不採信，一律回頭向通道查詢；callback 遺失時由 `RechargeJobs` 每 30 秒對 10 分鐘內建立的 `WAITING` 單主動查單補入帳，狀態轉為 `SUCCESS`；逾期的單每 60 秒掃描一次，關單前會再向通道查一次，確認未付才轉為 `CLOSED`（已付則照常入帳）。`CLOSED` 的單只有會計透過 `/admin/transactions/sync_recharge_order` 人工對單才能再入帳。

> 目前內建的通道只有 `MockPayChannel`（`app.pay.channel=mock`，未設定時預設）。只有明確設成 `mock` 時才會註冊 `/mock-channel/pay` 模擬付款端點，正式環境改接真實通道後此端點不存在。

---

## 系統設計細節

### 認證流程（Access + Refresh Token）

```mermaid
sequenceDiagram
    participant C as Client
    participant S as Server
    participant R as Redis

    C->>S: POST /login/create_token<br/>Header: JWT {RSA 加密密碼}
    S->>R: 登入限流檢查 login:limit:{ip / user-ip / user}
    S-->>S: RSA 解密 → BCrypt 驗證
    S->>R: SET refresh:{tokenId} (TTL 7d)
    S->>R: 成功後清除 user-ip 計數、記為信任 IP
    S-->>C: { accessToken(15min, sub+jti), refreshToken(7d) }

    C->>S: API call<br/>Authorization: Bearer {accessToken}
    S-->>S: 純 JWT 驗簽
    S->>R: GET blacklist:{jti}（未撤銷才放行）
    S->>R: rbac:user-roles / rbac:role-resources<br/>（DynamicAuthorizationManager）
    S-->>C: 200 OK / 403

    Note over C,S: accessToken 過期

    C->>S: POST /auth/refresh<br/>{ refreshToken }
    S->>R: GET refresh:{tokenId} + 驗未過期
    S-->>C: { accessToken(new) }

    C->>S: POST /login/logout
    S->>R: SET blacklist:{accessJti}（TTL = 剩餘效期）+ DEL refresh:{tokenId}
    S-->>C: 200 登出成功
```

### 授權（RBAC 動態授權）

`DynamicAuthorizationManager` 取代寫死的 `@PreAuthorize`，每次請求依序判斷：

1. 未認證 → 401
2. 具 `SUPER_ADMIN` 角色 → 放行
3. 請求未命中任何已登記資源（`resources` 表的 URL pattern + HTTP method）→ 登入即可放行
4. 已登記資源 → 使用者任一角色擁有該資源才放行，否則 403

內建角色：`SUPER_ADMIN`（超級管理員）、`ADMIN_STAFF`（行政，維護分類）、`CUSTOMER_SERVICE`（客服，後台訂單查詢、可跨團取消 / 結算 / 刪除品項）、`ACCOUNTANT`（會計，交易紀錄與儲值單對帳）。角色↔資源對照可透過 `/admin/rbac/*` 調整，並快取於 Redis。

> 注意：「跨團取消 / 結算 / 刪除品項」屬於資料層級（誰的訂單）的權限，是 `OrderService` 內建規則（`RESCUE_ROLES = SUPER_ADMIN, CUSTOMER_SERVICE`），**不受** `role_resources` 對照影響，無法透過 `/admin/rbac/*` 調整。

### 訂單生命週期

```mermaid
flowchart LR
    A["團主開團<br/>create_order<br/>status=OPEN"] --> B["會員下單<br/>create_user_order<br/>可用餘額檢查（扣除凍結額）<br/>Idempotency-Key 冪等"]
    B --> C["deadline 到<br/>Redis ZSET delay queue<br/>租約認領 → CLOSED"]
    C --> D["自動結算<br/>SETTLED / FAILED<br/>寫入通知收件匣 + WS 推送"]
```

### 訂單狀態流轉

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

### 結算扣款流程（CAS Pattern）

```mermaid
flowchart TD
    A[payOrder] --> B{訂單狀態?}
    B -->|SETTLED| X1[409 已結算]
    B -->|OPEN| X2[400 尚未截止]
    B -->|CANCELLED| X3[400 狀態不允許結算]
    B -->|CLOSED / FAILED| S

    subgraph TX1 [交易 1：executePayment]
        S[搶狀態<br/>UPDATE orders SET status = SETTLED<br/>WHERE status IN CLOSED, FAILED]
        S -->|affected = 0| X4[409 狀態已變更<br/>（同時結算）]
        S -->|affected = 1| C[依 user_id 分組<br/>加總 subtotal]
        C --> D[逐人 CAS 扣款<br/>UPDATE users SET balance = balance - amount<br/>WHERE user_id = ? AND balance >= ?]
        D -->|= 1| F[寫入 transactions]
        D -->|= 0| G[記入餘額不足名單<br/>繼續下一人]
        F --> H{全員試扣完?}
        G --> H
        H -->|否| D
        H -->|是，無人不足| I[寫入成功通知<br/>COMMIT → SETTLED]
        H -->|是，有人不足| R[整筆 ROLLBACK<br/>狀態、扣款一併退回]
    end

    R --> J[交易 2：markFailed<br/>條件式轉 FAILED + 寫入失敗通知<br/>回 400 列出不足名單]
```

> 餘額扣款以 SQL CAS（Compare-And-Swap）確保高併發下的一致性：`WHERE balance >= ?` 保證不會扣成負數。先搶訂單狀態再扣款，使自動重試與手動 `pay_order` 同時觸發時只有一方能扣款；餘額不足時試完所有人才回滾，才能一次列出所有不足的人。

### WebSocket 訊息通道

```mermaid
flowchart LR
    WS["ws://host:8591/ws<br/>(STOMP + SockJS)"]

    WS --> B["/user/queue/balance<br/>餘額已變動訊號（當事人）"]
    WS --> N["/user/queue/notification<br/>結算通知（當事人）"]
```

- **`/user/queue/balance`** 只推送「餘額已變動」訊號（`{ "type": "BALANCE_CHANGED", "reason": ... }`），**不帶餘額數值**；client 收到後應呼叫 `/order/get_user_account` 重新查詢。如此較舊的推送晚到時也不會蓋掉較新的餘額。
- **`/user/queue/notification`** 推送結算結果（`type: "SETTLEMENT"`、`notificationId`、`orderId`、`result`：`SETTLED` / `FAILED` / `ERROR`、`detail`）。通知與訂單狀態變更在同一交易寫入 `notifications` 表，斷線期間錯過的推送可透過 `/user/get_unread_notifications` 補拿，`/user/read_notification` 標記已讀。

Multi-instance 下透過 **Redis Pub/Sub** 由 `RedisWebSocketRelay` 轉送到對應實例的 WS session。

---

## Database Schema

```mermaid
erDiagram
    users ||--o{ orders : "created_by"
    users ||--o{ order_items : "user_id"
    users ||--o{ transactions : "user_id"
    stores ||--o{ orders : "store_id"
    stores ||--o{ menus : "store_id"
    orders ||--o{ order_items : "order_id"
    orders ||--o{ transactions : "order_id"
    menus ||--o{ order_items : "menu_id"
    users ||--o{ user_roles : "user_id"
    roles ||--o{ user_roles : "role_id"
    roles ||--o{ role_resources : "role_id"
    resources ||--o{ role_resources : "resource_id"
    users ||--o{ notifications : "user_id"
    users ||--o{ recharge_orders : "user_id"
    recharge_orders |o--o| transactions : "recharge_id"
    users ||--o{ order_item_idempotency_keys : "user_id"

    users        { varchar user_id PK
                   varchar user_name
                   bigint  balance }
    stores       { varchar store_id PK
                   varchar store_name
                   int     min_order_amount }
    menus        { int     menu_id PK
                   varchar store_id FK
                   int     unit_price
                   tinyint is_available }
    orders       { varchar order_id PK
                   varchar store_id FK
                   varchar created_by FK
                   varchar status "OPEN/CLOSED/SETTLED/..."
                   datetime deadline }
    order_items  { int     item_id PK
                   varchar order_id FK
                   varchar user_id FK
                   int     menu_id FK
                   int     quantity
                   int     subtotal "GENERATED" }
    transactions { varchar transaction_id PK
                   varchar user_id FK
                   varchar order_id FK "扣款時"
                   varchar recharge_id FK "儲值時, UNIQUE"
                   int     amount
                   int     closing_balance
                   varchar type "DEBIT/RECHARGE" }
    roles        { bigint  role_id PK
                   varchar name "SUPER_ADMIN/ADMIN_STAFF/..." }
    resources    { bigint  resource_id PK
                   varchar url_pattern
                   varchar http_method }
    user_roles   { varchar user_id FK
                   bigint  role_id FK }
    role_resources { bigint role_id FK
                   bigint  resource_id FK }
    notifications { varchar notification_id PK
                   varchar user_id FK
                   varchar order_id
                   varchar type
                   varchar dedup_key
                   datetime read_at "NULL=未讀" }
    recharge_orders { varchar recharge_id PK
                   varchar user_id FK
                   int     amount
                   varchar status "WAITING/SUCCESS/CLOSED"
                   datetime expire_at
                   datetime paid_at }
    order_item_idempotency_keys { bigint id PK
                   varchar user_id FK
                   varchar idempotency_key
                   int     item_id }
    categories   { int     category_id PK
                   varchar name
                   int     sort_order
                   tinyint is_deleted "軟刪除" }
```

**Enums**
- `OrderStatus`: `OPEN` → `CLOSED` → `SETTLED` / `FAILED` / `CANCELLED`
- `TradeType`: `DEBIT`（扣款）/ `RECHARGE`（儲值）
- `RechargeStatus`: `WAITING` → `SUCCESS` / `CLOSED`；`CLOSED` → `SUCCESS`（僅會計人工對單）
- `NotificationType`: `SETTLEMENT_SUCCEEDED` / `SETTLEMENT_SUCCEEDED_OWNER` / `SETTLEMENT_INSUFFICIENT` / `SETTLEMENT_BLOCKED` / `SETTLEMENT_FAILED_OWNER` / `SETTLEMENT_ABANDONED`

> - Refresh token 原為 `refresh_tokens` 資料表，已遷移至 Redis（見「技術決策」#1）。
> - `users.role` 舊欄位已於 V9 移除，角色改由 `user_roles` 多對多管理。
> - 同一張儲值單只會入帳一次（callback、主動查單、人工對單同時到也不會重複加值）：入帳先以條件式更新 `recharge_orders.status` 搶單（`markPaidIfIn`），搶到的一方才加值；`transactions.recharge_id` 的 UNIQUE 約束是第二道防線。

---

## 測試

```bash
./mvnw test                        # 全部測試（含 Testcontainers）
./mvnw test -Dtest=ClassName       # 單一 class
```

| 類型 | 工具 | 用途 |
|---|---|---|
| Service 單元測試 | JUnit 5 + Mockito | mock mapper，驗業務邏輯 |
| Controller 整合測試 | `@SpringBootTest` + MockMvc + Testcontainers | 真實 MySQL + Redis，驗完整 HTTP 流程 |
| Mapper 整合測試 | `@MybatisPlusTest` + Testcontainers | 驗複雜 SQL / XML query |

開發遵循 **TDD**：先寫測試（RED）→ 實作通過（GREEN）→ 重構（REFACTOR）。

---

## 專案結構

```
src/main/java/com/example/orderSystem/
├── aspect/         # AOP access log
├── config/         # Security, WebSocket, MyBatisPlus, OpenAPI, Redisson, 登入限流設定
├── controller/     # REST endpoints（認證、訂單、儲值與付款回呼、通知、分類、後台查詢、RBAC 管理）
├── dto/            # request / response / websocket 訊息
├── entity/         # 資料表對應實體
├── enums/          # OrderStatus, TradeType, RechargeStatus, NotificationType
├── event/          # BalanceChangedEvent（交易提交後才推送）
├── exception/      # 自訂例外 + 全域例外處理
├── mapper/         # MyBatis-Plus mappers
├── payment/        # PayChannel 抽象 + MockPayChannel
├── scheduler/      # 結算 delay queue（租約）、儲值查單 / 過期、冪等 key 清理
├── security/       # JWT filter, DynamicAuthorizationManager, WS 認證 interceptor
├── service/        # 業務邏輯 + Redis（token、RBAC 快取、限流）/ Pub/Sub / WS relay
└── util/           # JWT 簽發 / 驗簽、RSA 密碼解密（BCrypt 比對在 AuthService）

src/main/resources/
├── db/migration/   # Flyway migrations (V1–V12)
├── mapper/         # MyBatis XML
└── scripts/        # 結算隊列 Lua 腳本（claim / ack / retry / reclaim）
```

---

## 相關文件

- [`docs/SPEC.md`](docs/SPEC.md) — 完整 API 規格 + 商業規則
- [`openspec/`](openspec/) — Change proposals / designs / specs
- [`CLAUDE.md`](CLAUDE.md) — 開發者操作指令（Flyway、DB reset 等）

## 作者

[@AlleyCC](https://github.com/AlleyCC)

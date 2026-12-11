# PayPool - 團購訂單管理系統 API 規格書

## 1. 系統概述

PayPool 是一個團購/合資訂單管理系統的後端 API 服務，提供使用者認證、訂單建立與管理、帳戶餘額管理、支付結算等功能。

### 1.1 技術棧

| 項目 | 版本 / 說明 |
|------|------------|
| 語言 | Java 25 (LTS) |
| 框架 | Spring Boot 3.5.13 |
| 安全 | Spring Security (Stateless JWT) |
| 資料庫 | MySQL 8.0 (Docker) |
| 資料存取 | MyBatis-Plus 3.5.12 |
| JWT | JJWT 0.12.6 (RS256) |
| 密碼加密 | RSA (傳輸層) + BCrypt (儲存層) |
| JSON | Jackson (Spring Boot 內建) |
| 加密庫 | Bouncy Castle 1.80 (bcprov-jdk18on) |
| 即時通訊 | WebSocket (STOMP + SockJS) |
| Redis 用戶端 | Spring Data Redis (Lettuce);Redisson 3.52.0 只用於登入限流 |
| 排程 | Java DelayQueue |
| 工具 | Lombok |
| 建構 | Maven |
| 測試 | JUnit 5 + Mockito + Testcontainers (MySQL) |
| 埠號 | 8591 |

### 1.2 系統架構

```
Client (REST + WebSocket)
  │
  ├── HTTP ──→ [Spring Security Filter Chain] ── JwtAuthenticationFilter
  │                │
  │                ▼
  │            [Controller] ── REST API 端點、@Valid 參數驗證
  │                │
  │                ▼
  │            [Service] ── 商業邏輯、@Transactional 事務管理
  │                │
  │                ▼
  │            [Mapper] ── MyBatis-Plus BaseMapper + 自訂 XML
  │                │
  │                ▼
  │            [MySQL 8.0] ── paypool 資料庫
  │
  └── WS ───→ [WebSocket (STOMP)] ── 即時餘額同步 / 結算通知
                   │
                   ▼
               [DelayQueue] ── deadline 到期觸發自動結算
```

---

## 2. 認證機制

### 2.1 登入流程

```
1. Client 將密碼以 RSA 公鑰加密
2. POST /login/create_token
   - Header: Authorization: JWT <RSA加密密碼>
   - Body: { "userId": "xxx" }
3. Server:
   a. 登入限流(見 2.8):被擋即回 401「帳密錯誤」,不進行後續步驟
   b. RSA 私鑰解密密碼
   c. BCrypt 比對資料庫儲存的雜湊值
   d. 登入成功:該「帳號 + IP」的限流計數歸零,IP 記為該帳號的受信任 IP
   e. 簽發 Access Token (JWT RS256, 15min) + Refresh Token (UUID, 7d 存入 Redis)
4. 回傳: { "accessToken": "<JWT>", "refreshToken": "<UUID>", "expiresIn": 900 }
```

### 2.2 Token 驗證

- 受保護的 API 需在 Header 帶上 `Authorization: Bearer <JWT>`
- `jwtAuthInterceptor` 執行以下檢查:
  1. Header 格式是否正確
  2. JWT 簽章是否有效 (RS256 公鑰驗證)
  3. Token 是否過期
- 驗證通過後，將 `userId` (JWT subject) 存入 `request.setAttribute("userId", ...)`
- Access Token 為短命 token (15 分鐘)，驗證時不查 DB：驗簽後只查 Redis 黑名單（登出撤銷），因此不是純 stateless

### 2.3 Token 架構 (Access + Refresh)

系統採用雙 Token 架構：

| Token | 有效期 | 儲存位置 | 用途 |
|-------|--------|---------|------|
| Access Token | 15 分鐘 | Client memory / cookie | 呼叫 API，不查 DB |
| Refresh Token | 7 天 | httpOnly cookie | 換發新的 Access Token |

**Refresh 流程：**
1. Access Token 過期 → API 回傳 401
2. 前端用 Refresh Token 呼叫 `POST /auth/refresh`
3. Server 查 Redis（`refresh:{tokenId}`）確認 Refresh Token 仍存在（登出時會被刪除）
4. 簽發新 Access Token，使用者無感

### 2.4 登出機制

- `POST /login/logout` 將當前 Access Token 的 `jti` 加入 Redis 黑名單（TTL = 該 token 剩餘效期），並刪除 Redis 中的 Refresh Token（`refresh:{tokenId}`）
- 被拉黑的 Access Token 立即失效，不必等 15 分鐘自然過期（Redis 故障時黑名單檢查 fail-open，見 `TokenAuthenticator`）
- Refresh Token 刪除後，無法再換發新 Access Token

### 2.5 受保護的 API 路徑

| 路徑 | 需要認證 |
|------|---------|
| `POST /login/create_token` | No |
| `POST /auth/refresh` | No |
| `POST /login/logout` | Yes |
| `GET /order/get_all_shops` | Yes |
| `GET /order/get_all_orders` | Yes |
| `GET /order/get_user_account` | Yes |
| `GET /order/get_order_detail` | Yes |
| `POST /order/create_order` | Yes |
| `POST /order/create_user_order` | Yes |
| `POST /order/delete_user_order` | Yes |
| `POST /order/cancel_order` | Yes |
| `POST /order/pay_order` | Yes |
| `GET /user/get_user_transaction_record` | Yes |
| `POST /user/create_recharge_order` | Yes |
| `GET /user/get_recharge_order` | Yes |
| `POST /pay/notify/**` | No (付款通道回呼,內容不採信、一律回頭查單) |
| `POST /mock-channel/pay` | No (模擬通道,僅 `app.pay.channel=mock`) |
| `GET /user/get_unread_notifications` | Yes |
| `POST /user/read_notification` | Yes |
| `WS /ws` | Yes (STOMP 連線時驗證 JWT) |
| `POST /category/create_category` | Yes + RBAC 授權(見 2.7) |
| `PATCH /category/update_category` | Yes + RBAC 授權(見 2.7) |
| `POST /category/delete_category` | Yes + RBAC 授權(見 2.7) |
| `GET /category/get_categories` | Yes |
| `/admin/rbac/**` | Yes + 僅超級管理員(見 2.7) |
| `GET /admin/orders/**` | Yes + RBAC 授權(客服,見 2.7) |
| `GET /admin/transactions/**` | Yes + RBAC 授權(會計,見 2.7) |
| `POST /admin/transactions/**` | Yes + RBAC 授權(會計,見 2.7) |

> 免登入白名單集中定義於 `SecurityConstants.WHITE_LIST`;「需要認證」的端點中,
> 只有登記於 `resources` 表的才另外受 RBAC 角色授權管制,其餘登入即可。

### 2.6 金鑰檔案

金鑰檔案存放於專案目錄外，與專案同層的 `./key/` 資料夾下，不納入版本控制。

```
parent-directory/
├── paypool/              ← 專案根目錄
│   ├── src/
│   ├── pom.xml
│   └── ...
└── key/                  ← 金鑰目錄 (專案外)
    ├── private_key.pem
    ├── public_key.pem
    ├── password_private.key
    └── password_public.key
```

| 檔案 | 用途 |
|------|------|
| `../key/private_key.pem` | JWT 簽章 (RS256 Private Key) |
| `../key/public_key.pem` | JWT 驗證 (RS256 Public Key) |
| `../key/password_private.key` | 登入密碼 RSA 解密 |
| `../key/password_public.key` | 登入密碼 RSA 加密 (Client 端使用) |

金鑰路徑透過 `application.properties` 設定：

```properties
app.jwt.private-key=../key/private_key.pem
app.jwt.public-key=../key/public_key.pem
app.password.private-key=../key/password_private.key
app.password.public-key=../key/password_public.key
```

### 2.7 RBAC 動態授權

#### 2.7.1 模型

一個帳號可擁有多個角色,一個角色可對應多個資源(後端 API);
帳號的有效權限為所有角色權限之聯集。授權規則存於 DB,管理端調整後
**即時生效**(不重啟服務、不重新登入)。

```
users ──< user_roles >── roles ──< role_resources >── resources(url_pattern + http_method)
```

- 角色:`SUPER_ADMIN`(超級管理員)、`ADMIN_STAFF`(行政)、`CUSTOMER_SERVICE`(客服)、`ACCOUNTANT`(會計)
- **`roles` 是員工名冊**:只收錄「全系統有效、由管理員指派、跟人走」的職能。
  團長/團員是訂單週期內的身分(`orders.created_by` / `order_items.user_id`),不是角色;
  一般使用者的 `user_roles` 為空(零角色),仍可使用所有未登記於 `resources` 的端點
- **超級管理員恆具全部權限**:授權層程式碼不變量,不依賴 `role_resources`,不可經管理端移除
- JWT access token 為**純身份憑證**(只含 `sub` + `jti`,無 role claim);
  「能做什麼」由 `DynamicAuthorizationManager` 每次請求查詢(Redis → DB)

#### 2.7.2 授權判斷順序(每次請求)

```
1. 白名單(SecurityConstants.WHITE_LIST)→ 放行
2. 未認證(無/過期/無效 token)→ 401
3. 使用者角色含 SUPER_ADMIN → 放行
4. 請求未命中 resources 表任何 pattern → 放行(登入即可)
5. 命中 → 任一角色被授權該資源 → 放行;否則 403
```

#### 2.7.3 錯誤語意(前端依此分流)

| 狀態 | 回應 body | 意義 |
|------|-----------|------|
| 401 | `{"status":401,"detail":"未登入或憑證已失效"}` | 未登入 → 導向登入頁 |
| 403 | `{"status":403,"detail":"權限不足"}` | 已登入但無權限 → 顯示提示 |

#### 2.7.4 快取與降級

| Redis key | 內容 | 失效時機 |
|-----------|------|---------|
| `rbac:user-roles:{userId}` | 使用者的角色名清單 | 管理端調整該使用者角色時刪除 |
| `rbac:role-resources:{roleName}` | 角色可用資源清單 | 管理端調整該角色權限時刪除 |
| `rbac:resources:all` | 全部已登記資源 | TTL(24h)到期 |

- Cache-Aside:讀 miss 補快取;寫 DB 後**刪 key**(不更新),TTL 24h 兜底
- **降級**:Redis 故障時直接查 DB,授權功能不中斷;
  jti 黑名單檢查同樣 fail-open(token 仍受簽章 + 15 分鐘效期保護)

#### 2.7.5 管理端 API(僅超級管理員)

| Method | Path | 說明 |
|--------|------|------|
| GET | `/admin/rbac/get_roles` | 列出所有角色 |
| GET | `/admin/rbac/get_resources` | 列出所有已登記資源 |
| GET | `/admin/rbac/get_role_resources?roleName=X` | 查某角色被授權的資源 |
| POST | `/admin/rbac/update_role_resources` | 全量替換角色的資源 `{roleName, resourceIds[]}` |
| POST | `/admin/rbac/update_user_roles` | 全量替換使用者的角色 `{userId, roleNames[]}` |

- 全量替換語意:空陣列 = 清空;含不存在的 id/name → 400 整批拒絕
- 角色/使用者不存在 → 404;寫入成功後立即失效對應快取

#### 2.7.6 後台端點(依角色授權)

一般查詢端點只回呼叫者參與的資料(見 3.x 各端點);需要跨使用者檢視的職能改走獨立端點,
由 `role_resources` 決定誰能呼叫。除了會計的人工對單,這些端點**只唯讀**。

| Method | Path | 授權角色 | 說明 |
|--------|------|---------|------|
| GET | `/admin/orders/get_all_orders` | 客服 | 分頁取得全系統訂單 |
| GET | `/admin/orders/get_order_detail?orderId=X` | 客服 | 取得任一訂單明細 |
| GET | `/admin/transactions/get_user_transaction_record?userId=X` | 會計 | 取得指定使用者的交易紀錄(使用者不存在 → 404,不回空清單) |
| GET | `/admin/transactions/get_all_transactions` | 會計 | 分頁取得全體交易紀錄,可依 type / userId / from / to 篩選(見 3.6) |
| GET | `/admin/transactions/get_recharge_orders` | 會計 | 分頁取得儲值單,可依 status / userId / from / to 篩選(見 3.6) |
| POST | `/admin/transactions/sync_recharge_order?rechargeId=X` | 會計 | 人工對單:重新向通道查詢,已付款即入帳(見 7.5) |

> 人工對單是 POST,必須另外登記 `('/admin/transactions/**', 'POST')`(V12):
> 未登記的端點預設「登入即可」,漏登會讓任何使用者都能觸發對單。
>
> 取消訂單與刪除品項**不走後台端點**:兩者維持原端點、不登記於 `resources`,
> 由 service 層判斷「開團者 or 客服 / 超級管理員」。授權層回答「能不能呼叫這支 API」,
> service 層回答「能不能動這一筆資料」。

#### 2.7.7 資料表(V6/V7/V9 migration)

| 表 | 重點欄位 | 約束 |
|----|---------|------|
| `roles` | `name`(角色代碼)、`status` | `UNIQUE(name)` |
| `resources` | `url_pattern`、`http_method`(GET/…/ALL) | `UNIQUE(url_pattern, http_method)` |
| `user_roles` | `user_id`、`role_id` | `UNIQUE(user_id, role_id)`、FK CASCADE |
| `role_resources` | `role_id`、`resource_id` | `UNIQUE(role_id, resource_id)`、FK CASCADE |

> `users.role` 舊欄位已於 V9 移除(兩段式遷移完成),角色一律以 `user_roles` 為準。

### 2.8 登入限流

暴力猜密碼沒有單一個 key 擋得住:只依 IP,攻擊者換 IP 就繞過;只依帳號鎖定,攻擊者可以故意輸錯把別人鎖住。所以分三層,在解密密碼之前依序判斷:

| 層 | 計數對象 | 預設上限 | 對付 | 歸零 |
|----|---------|---------|------|------|
| L1 | 來源 IP | 每 1 分鐘 5 次 | 單一來源大量請求、密碼噴灑 | 不歸零 |
| L2 | 帳號 + 來源 IP | 每 15 分鐘 5 次 | 暴力破解同一帳號 | 該組合登入成功即歸零 |
| L3 | 帳號(僅計不受信任 IP) | 每 1 小時 20 次 | 分散式 IP 猜同一帳號 | 不歸零 |

- **計的是嘗試次數**:先取得許可再驗證密碼,併發請求也最多只有上限數量進入密碼驗證
- **滑動時間窗**:使用 Redisson `RRateLimiter`,每個許可在取得後滿一個時間窗才釋放,沒有固定窗口交界處兩倍流量的問題
- **受信任 IP**:登入成功的 IP 記為該帳號的受信任 IP,保留 30 天(每次成功重新計算)。受信任 IP 不計入也不受 L3 限制,仍受 L1、L2 限制;攻擊者觸發 L3 時,帳號本人從常用的 IP 仍可登入
- **帳號 key**:取請求帶的 `userId`,轉小寫;帳號不存在也照樣計數,不能從限流行為判斷帳號是否存在。`users.user_id` 的 collation(`utf8mb4_0900_ai_ci`)不分大小寫也不分重音,`alicé` 在 DB 會查到 `alice`,所以 `userId` 只允許英數字與 `.` `_` `-`,否則 400,避免同一帳號用不同寫法取得多組額度
- **來源 IP**:取 TCP 連線位址(`getRemoteAddr()`),不採信 `X-Forwarded-For`。日後前面加反向代理時,以 `server.forward-headers-strategy` 與可信代理設定處理,限流程式不用改
- **回應**:被擋時回應與帳密錯誤完全相同(401「帳密錯誤」),不帶 `Retry-After`
- **故障**:限流元件存取 Redis 出錯(逾時、連線重建中)時 fail-open,放行並記 warn log。Redis 整台掛掉時登入本身就無法寫入 Refresh Token,不受此影響
- **設定**:`app.login-limit.ip|user-ip|user.rate`、`.interval`,`app.login-limit.trusted-ip-ttl`;`app.login-limit.redis-timeout`(預設 300ms,不重試)是限流每次等 Redis 回應的上限,逾時即 fail-open,不沿用 `spring.data.redis.timeout`;`app.login-limit.redis-connect-timeout`(預設 2s)是建立連線的上限,連線只建一次,放寬以免遠端或 TLS 交握較慢時連線永遠建不起來
- **調整門檻立即生效**:key 名稱含上限與時間窗(例如 `5-60s`),改設定後改用新 key,舊 key 自然過期

| Redis key | 型別 | 說明 |
|-----------|------|------|
| `login:limit:ip:{rate}-{秒}s:{ip}` | RRateLimiter | L1,TTL = 時間窗 |
| `login:limit:user-ip:{rate}-{秒}s:{userId}:{ip}` | RRateLimiter | L2,TTL = 時間窗 |
| `login:limit:user:{rate}-{秒}s:{userId}` | RRateLimiter | L3,TTL = 時間窗 |
| `login:trusted:{userId}` | RSetCache | 受信任 IP,每個成員各自 30 天 TTL |

---

## 3. API 規格

### 3.1 回應格式

**成功 (2xx)：** 直接回傳資料，不額外包裝。

```json
// 回傳物件
{ "orderId": "ord-001", "orderName": "午餐鍋貼團", ... }

// 回傳陣列
[{ "storeId": "store001", "storeName": "八方雲集(烏日店)" }, ...]

// 僅訊息
{ "message": "扣款成功" }
```

**失敗 (4xx/5xx)：** 採用 RFC 7807 Problem Details 格式，由 `@ControllerAdvice` + Spring Boot 內建 `ProblemDetail` 統一處理。

```json
{ "status": 400, "detail": "必須輸入 orderId" }
```

| 欄位 | 型別 | 說明 |
|------|------|------|
| `status` | int | HTTP 狀態碼 |
| `detail` | String | 具體錯誤訊息 |

> 注：實際回應中 Spring Boot 會自動附帶 `type`、`title`、`instance` 欄位（RFC 7807 規範），文件中省略。

#### 分頁參數

分頁查詢端點共用同一組 query 參數契約,範圍宣告在 controller 參數上(`PageLimits`):

| 欄位 | 型別 | 必填 | 預設 | 合法範圍 |
|------|------|------|------|---------|
| page | int | N | 1 | `>= 1` |
| size | int | N | 10 | `1 ~ 20` |

超出範圍回 400(不會自動修正成合法值),`detail` 指出是哪個參數,例如:

```json
{ "status": 400, "detail": "size 必須介於 1 到 20" }
```

適用端點:`GET /order/get_all_shops`、`GET /order/get_all_orders`、`GET /admin/orders/get_all_orders`、`GET /category/get_categories`。

---

### 3.2 認證 API

#### POST `/login/create_token`

登入取得 JWT Token。

**Request:**

| 位置 | 欄位 | 型別 | 必填 | 說明 |
|------|------|------|------|------|
| Header | Authorization | String | Y | 格式: `JWT <RSA加密後的密碼>` |
| Body | userId | String | Y | 使用者帳號,最多 20 字元,只允許英數字與 `.` `_` `-` |

**Response 200 OK:**

```json
{
  "accessToken": "eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9...",
  "refreshToken": "550e8400-e29b-41d4-a716-446655440000",
  "expiresIn": 900
}
```

**Response 400 Bad Request:** `userId` 空白、超過 20 字元,或含英數字與 `.` `_` `-` 以外的字元

**Response 401 Unauthorized:** 帳密錯誤,或嘗試次數超過登入限流(見 2.8),兩者回應相同

```json
{ "status": 401, "detail": "帳密錯誤" }
```

---

#### POST `/auth/refresh`

使用 Refresh Token 換發新的 Access Token。

**Request:**

| 位置 | 欄位 | 型別 | 必填 | 說明 |
|------|------|------|------|------|
| Body | refreshToken | String | Y | Refresh Token UUID |

**Response 200 OK:**

```json
{
  "accessToken": "eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9...(新的)",
  "expiresIn": 900
}
```

**Response 401 Unauthorized:**

```json
{ "status": 401, "detail": "Refresh Token 已失效" }
```

---

#### POST `/login/logout`

登出，撤銷 Refresh Token。

**Request:**

| 位置 | 欄位 | 型別 | 必填 | 說明 |
|------|------|------|------|------|
| Header | Authorization | String | Y | 格式: `Bearer <JWT>` |
| Body | refreshToken | String | Y | 要撤銷的 Refresh Token UUID |

**Response 200 OK:**

```json
{ "message": "登出成功" }
```

---

### 3.3 訂單 API

#### GET `/order/get_all_shops`

分頁取得店家列表(需登入,任何角色皆可)。依 `minOrderAmount` 由低到高排序,同值再依 `storeId` 排序,確保翻頁時不重複、不遺漏。

**Request:**

| 位置 | 欄位 | 型別 | 必填 | 說明 |
|------|------|------|------|------|
| Query | storeName | String | N | 店家名稱部分比對;前後空白忽略,空白視同未帶。`%`、`_` 視為一般字元 |
| Query | page / size | int | N | 見 3.1「分頁參數」 |

**Response 200 OK:**

```json
{
  "records": [
    { "storeId": "store002", "storeName": "茶湯會(烏日中山店)", "minOrderAmount": 250 },
    { "storeId": "store003", "storeName": "炒飯超人(公益店)",   "minOrderAmount": 300 },
    { "storeId": "store001", "storeName": "八方雲集(烏日店)",   "minOrderAmount": 350 }
  ],
  "page": 1,
  "size": 10,
  "total": 3,
  "totalPages": 1
}
```

每筆只回 `storeId`、`storeName`、`minOrderAmount`,不含電話、地址與時間戳。

---

#### GET `/order/get_all_orders`

取得**可跟團清單**:所有 OPEN 狀態的訂單,不以是否參與為條件(否則沒人能發現可跟的團)。
只回摘要欄位(orderId、orderName、deadline、minOrderAmount),**不含參與者與品項** ——
那些屬於訂單明細,只有參與者讀得到。
需要檢視不限狀態的全系統訂單請改用 `GET /admin/orders/get_all_orders`(限客服)。

兩個訂單列表(本端點與 `GET /admin/orders/get_all_orders`)皆依建立時間由新到舊排序,同秒再依 `orderId` 排序,確保翻頁時不重複、不遺漏。

**Request:** `page` / `size`,見 3.1「分頁參數」

**Response 200 OK:**

```json
[
  {
    "orderId": "ord-001",
    "orderName": "午餐鍋貼團",
    "deadline": "2025-04-10T12:00:00",
    "minOrderAmount": 350
  }
]
```

---

#### GET `/order/get_user_account`

查詢**自己的**帳戶餘額。查詢對象一律取自憑證身分。

**Request:**

| 位置 | 欄位 | 型別 | 必填 | 說明 |
|------|------|------|------|------|

無參數。舊版的 `userId` query param 已移除;即使帶入也會被忽略,不會回傳他人餘額。

**Response 200 OK:**

```json
{
  "balance": 5000,
  "availableBalance": 4840
}
```

**Response 400 Bad Request:**

```json
{ "status": 400, "detail": "必須輸入 userId" }
```

---

#### GET `/order/get_order_detail`

取得訂單明細 (含所有使用者的訂購品項)。**限該訂單的參與者**(發起者或曾在其中下單者);
非參與者回 403,回應不含訂單任何欄位。**訂單不存在時同樣回 403**(與「不是你的訂單」
完全相同的回應),否則可藉 403/404 的差別試出系統中存在哪些訂單。
需要檢視任一訂單請改用 `GET /admin/orders/get_order_detail`(限客服)。

**Request:**

| 位置 | 欄位 | 型別 | 必填 | 說明 |
|------|------|------|------|------|
| Query | orderId | String | Y | 訂單 ID (UUID) |

**Response 200 OK:**

```json
{
  "orderId": "ord-002",
  "orderName": "下午茶飲料團",
  "minOrderAmount": 250,
  "deadline": "2025-04-15 15:00:00",
  "status": "OPEN",
  "createdBy": "bob",
  "createdAt": "2025-04-15 13:00:00",
  "orderItems": [
    {
      "itemId": 6,
      "userId": "alice",
      "userName": "Alice Chen",
      "productName": "珍珠奶茶(大)",
      "unitPrice": 55,
      "quantity": 1,
      "subtotal": 55
    },
    {
      "itemId": 7,
      "userId": "bob",
      "userName": "Bob Wang",
      "productName": "芒果綠茶(大)",
      "unitPrice": 60,
      "quantity": 2,
      "subtotal": 120
    }
  ]
}
```

**Response 404 Not Found:**

```json
{ "status": 404, "detail": "訂單不存在" }
```

---

#### POST `/order/create_order`

建立新的團購訂單。

**Request:**

| 位置 | 欄位 | 型別 | 必填 | 說明 |
|------|------|------|------|------|
| Header | Authorization | String | Y | `Bearer <JWT>` |
| Body | storeId | String | Y | 店家 ID |
| Body | orderName | String | Y | 訂單名稱 |
| Body | deadline | String | Y | 截止時間，格式: `yyyy-MM-dd HH:mm:ss` |

**Response 201 Created:**

```json
{ "orderId": "550e8400-...", "storeId": "store001" }
```

**Response 404 Not Found:**

```json
{ "status": 404, "detail": "店家不存在" }
```

**業務邏輯:**
1. 驗證 storeId 是否存在於 `stores`
2. 產生 UUID 作為 `order_id`
3. 初始狀態 `status = 'OPEN'`
4. 建立者為 JWT 中的 userId
5. 將 deadline 排入 DelayQueue，到期自動觸發結算

---

#### POST `/order/create_user_order`

使用者在訂單中新增品項。

**Request:**

| 位置 | 欄位 | 型別 | 必填 | 說明 |
|------|------|------|------|------|
| Header | Authorization | String | Y | `Bearer <JWT>` |
| Header | Idempotency-Key | String | N | 一次下單意圖的識別碼(建議 UUID),重送時沿用同一個值;1–64 個英數字、`-`、`_`,區分大小寫 |
| Body | orderId | String | Y | 訂單 ID |
| Body | menuId | int | Y | 菜單項目 ID (FK → menus) |
| Body | quantity | int | Y | 數量 |

**Response 201 Created:**

```json
{ "message": "下單成功", "itemId": 123 }
```

同一 `Idempotency-Key` 的重送回傳第一次的 `itemId`,並附回應 header `Idempotent-Replayed: true`;第一次下單不帶此 header。

**Response 404 Not Found / 400 Bad Request:**

```json
{ "status": 404, "detail": "該筆訂單不存在" }
{ "status": 400, "detail": "餘額不足" }
{ "status": 400, "detail": "Idempotency-Key 格式錯誤:限 1 到 64 個英數字、- 或 _" }
```

**業務邏輯:**
1. 帶 `Idempotency-Key` 時先驗證格式,不合法則拒絕
2. 以 `SELECT ... FOR UPDATE` 鎖住該使用者的 `users` 那一行,序列化同一使用者的併發下單(見 7.2「併發下單的凍結不變式」)
3. 帶 `Idempotency-Key` 時查詢 `order_item_idempotency_keys`;若同一使用者已有同一 key 的記錄,直接回傳該記錄的 `itemId`(回放),不執行以下步驟、不推播(見 7.2「下單的 Idempotency-Key」)
4. 確認訂單存在且狀態為 OPEN
5. 確認訂單未過截止時間 (`deadline`),已過期則拒絕
6. 查詢 `menus` 取得 `product_name` 和 `unit_price`,驗證品項存在且供應中
7. 計算使用者可用餘額 = 最新帳戶餘額 - 所有 OPEN、CLOSED 及 FAILED 訂單的未結金額(必須在取得鎖之後才讀)
8. 餘額不足則拒絕
9. 寫入 `order_items`(含品名與單價快照);帶 key 時接著寫入 key 記錄(含新品項的 `item_id`)
10. 同一使用者可重複點相同品項(例如多訂幾份);不帶 key、或帶不同 key 時各自寫入
11. 交易 commit 後,透過 WebSocket 推送當事人的可用餘額更新

---

#### POST `/order/delete_user_order`

刪除訂單品項或整筆訂單。

**Request:**

| 位置 | 欄位 | 型別 | 必填 | 說明 |
|------|------|------|------|------|
| Header | Authorization | String | Y | `Bearer <JWT>` |
| Body | orderId | String | Y | 訂單 ID |
| Body | itemId | String/int | Y | 品項 ID，傳 `"all"` 則刪除整筆訂單 |

**Response 200 OK:**

```json
{ "message": "刪除成功" }
```

**Response 403 Forbidden:**

```json
{ "status": 403, "detail": "無權限刪除此品項" }
```

**Response 409 Conflict**（`itemId = "all"` 時，檢查通過後狀態才被改掉，例如剛好到截止時間開始結算）:

```json
{ "status": 409, "detail": "訂單狀態已變更，無法刪除" }
```

**權限規則:**
- **客服 / 超級管理員**: 可刪除任何訂單中的任何品項(跨 ownership 的救援操作,
  依呼叫者當下的系統角色判斷,角色撤銷後下一個請求立即失效)
- **開團者** (orders.created_by): 可刪除自己開的團中所有品項
- **一般使用者**: 只能刪除自己的品項

> 本端點**未登記於 `resources`**:授權層只管「能不能呼叫這支 API」(登入即可),
> 「能不能動這一筆」由 service 層判斷。

**業務邏輯:**
- 僅限訂單狀態為 OPEN 時可刪除
- `itemId = "all"`: 以條件式寫入 `UPDATE orders SET status = 'CANCELLED' WHERE order_id = ? AND status = 'OPEN'` 改為 CANCELLED，成功才從 DelayQueue 移除排程；`affected_rows = 0` 回 409（見 7.3「訂單狀態一律條件式寫入」）
- `itemId = <id>`: 刪除單筆 `order_items`
- 透過 WebSocket 推送當事人的可用餘額更新

---

#### POST `/order/cancel_order`

團主取消訂單（OPEN 或 CLOSED 狀態）。

**Request:**

| 位置 | 欄位 | 型別 | 必填 | 說明 |
|------|------|------|------|------|
| Header | Authorization | String | Y | `Bearer <JWT>` |
| Body | orderId | String | Y | 訂單 ID |

**Response 200 OK:**

```json
{ "message": "訂單已取消" }
```

**Response 403 / 400 / 409:**

```json
{ "status": 403, "detail": "僅開團者、客服或超級管理員可取消訂單" }
{ "status": 400, "detail": "僅 OPEN 或 CLOSED 狀態的訂單可取消" }
{ "status": 409, "detail": "訂單狀態已變更，無法取消" }
```

**業務邏輯:**
1. 確認當前用戶為開團者或 admin
2. 確認訂單狀態為 OPEN 或 CLOSED
3. 條件式更新狀態 → CANCELLED：`UPDATE orders SET status = 'CANCELLED' WHERE order_id = ? AND status IN ('OPEN', 'CLOSED')`。`affected_rows = 0` 代表第 2 步之後狀態已被改掉（例如同時結算成功），回 409，不可把 SETTLED 蓋成 CANCELLED
4. 從 DelayQueue 移除排程任務
5. 透過 WebSocket 通知同訂單所有用戶

---

#### POST `/order/pay_order`

手動結算訂單（用於 FAILED 狀態重試，或自動重試次數用完、停在 CLOSED 的訂單）。正常流程由 DelayQueue 自動觸發結算。

**權限:** 僅開團者、客服（`CUSTOMER_SERVICE`）或超級管理員（`SUPER_ADMIN`）可呼叫;參與者與其他使用者回 403。權限檢查在訂單狀態檢查之前（訂單不存在仍回 404）。

**Request:**

| 位置 | 欄位 | 型別 | 必填 | 說明 |
|------|------|------|------|------|
| Header | Authorization | String | Y | `Bearer <JWT>` |
| Body | orderId | String | Y | 訂單 ID |

**Response 200 OK:**

```json
{ "message": "扣款成功" }
```

**Response 404 Not Found / 403 Forbidden / 400 Bad Request / 409 Conflict:**

```json
{ "status": 404, "detail": "訂單不存在" }
{ "status": 403, "detail": "僅開團者、客服或超級管理員可結算訂單" }
{ "status": 409, "detail": "該訂單已結算，無法進行付款" }
{ "status": 409, "detail": "訂單狀態已變更，無法結算" }
{ "status": 400, "detail": "餘額不足:alice, bob" }
```

餘額不足時 `detail` 列出**所有**餘額不足的使用者。

**業務邏輯 (��用 `@Transactional`):**
1. 確認訂單存在且狀態為 CLOSED 或 FAILED（SETTLED 回傳 409，OPEN 回傳 400）
2. 搶下訂單狀態：`UPDATE orders SET status = 'SETTLED' WHERE order_id = ? AND status IN ('CLOSED', 'FAILED')`。`affected_rows = 0` 代表同時有別的請求先結算了（或訂單已被取消），回傳 409 且不扣任何人（見 7.3「同一張單只能扣一次」）
3. 依 `order_items` 按 `user_id` 分組，加總每人 `subtotal`
4. 逐一對每位使用者執行 CAS 扣款：`UPDATE users SET balance = balance - ? WHERE user_id = ? AND balance >= ?`
5. `affected_rows = 1` → 扣款成功，讀取新 balance，寫入 `transactions` (type='DEBIT')
6. `affected_rows = 0` → 記下此人，**繼續扣下一位**（試扣完所有人才知道誰不夠）
7. 有任何人不足 → rollback 所有扣款（第 2 步搶下的狀態也一起退回）；再開**另一個交易**，條件式把狀態改為 FAILED（`status IN ('CLOSED','FAILED')`）並寫入失敗通知。條件不成立（已被別人結算）就不改狀態、不寫通知
8. 全部成功 → 在**同一個交易**寫入結算成功通知，commit，狀態即為第 2 步寫入的 SETTLED
9. commit 之後，逐則透過 WebSocket 推送剛寫入的通知 (`/user/queue/notification`)；推播失敗只記 log，不影響結果（見 7.5）
10. 扣款成功時，再對每位參與者推送餘額變動信號 (`/user/queue/balance`，reason =「結算：{訂單名稱}」)；同樣盡力送達

---

### 3.4 使用者 API

#### GET `/user/get_user_transaction_record`

查詢當前登入使用者的交易紀錄(**僅本人**)。會計對帳請改用
`GET /admin/transactions/get_user_transaction_record?userId=X`。

**Request:**

| 位置 | 欄位 | 型別 | 必填 | 說明 |
|------|------|------|------|------|
| Header | Authorization | String | Y | `Bearer <JWT>` |

**Response 200 OK:**

```json
[
  {
    "transactionId": "txn-init-alice",
    "amount": 5000,
    "createdAt": "2025-04-01 09:00:00"
  },
  {
    "transactionId": "txn-ord001-alice",
    "amount": -105,
    "createdAt": "2025-04-10 12:30:00"
  }
]
```

**業務邏輯:**
- `amount` 正數 = 儲值 (type='RECHARGE')
- `amount` 負數 = 扣款 (type='DEBIT')

#### GET `/user/get_unread_notifications`

分頁查詢當前登入使用者的未讀通知(**僅本人**,不接受 userId 參數),依建立時間新到舊。前端在 WebSocket 連線/重連後呼叫一次,補齊離線期間錯過的推播。

**Request:**

| 位置 | 欄位 | 型別 | 必填 | 說明 |
|------|------|------|------|------|
| Header | Authorization | String | Y | `Bearer <JWT>` |
| Query | page | int | N | 預設 1 |
| Query | size | int | N | 預設 10,上限 20 |

**Response 200 OK:**

```json
{
  "records": [
    {
      "notificationId": "5f0c…",
      "type": "SETTLEMENT_INSUFFICIENT",
      "orderId": "ord-002",
      "content": "「下午茶飲料團」結算失敗:你的餘額不足 55 元,請儲值後聯繫團主重新結算",
      "createdAt": "2026-10-08T12:00:00.123"
    }
  ],
  "page": 1, "size": 10, "total": 1, "totalPages": 1
}
```

#### POST `/user/read_notification`

將自己的一則通知標為已讀。

**Request:**

| 位置 | 欄位 | 型別 | 必填 | 說明 |
|------|------|------|------|------|
| Header | Authorization | String | Y | `Bearer <JWT>` |
| Body | notificationId | String | Y | 通知 ID |

**Response 200 OK:**

```json
{ "message": "已標為已讀" }
```

**Response 404 Not Found:**

```json
{ "status": 404, "detail": "通知不存在" }
```

**業務邏輯:**
- `UPDATE notifications SET read_at = NOW() WHERE notification_id = ? AND user_id = ? AND read_at IS NULL`
- 影響 0 列時再確認是否為本人已讀過的通知:是 → 200(重複標記視為成功);否 → 404
- 別人的通知與不存在的通知一律 404,不透露該 id 是否存在

---

### 3.5 儲值 API

流程與狀態機見 7.5。

#### POST `/user/create_recharge_order`

建立儲值單並向付款通道建立付款。儲值對象一律是登入者本人,body 帶 `userId` 會被忽略。

**Request Body:**

```json
{ "amount": 500 }
```

| 欄位 | 規則 |
|------|------|
| amount | 必填,1 ~ 50000 的整數(`1.5` 這類小數回 400,不會被截成 1) |

**Response 200 OK:**

```json
{
  "rechargeId": "3f0c...",
  "userId": "alice",
  "amount": 500,
  "status": "WAITING",
  "createdAt": "2026-10-08 10:00:00",
  "expireAt": "2026-10-08 10:15:00",
  "paidAt": null,
  "payInfo": "mock://pay/3f0c..."
}
```

| 情況 | 回應 |
|------|------|
| amount 不合法 | 400 |
| 付款通道建立付款失敗 | 502,儲值單標記為 CLOSED(不留下 WAITING 的單) |

#### GET `/user/get_recharge_order?rechargeId=X`

查詢自己的儲值單(回應同上,不含 `payInfo`)。他人的單與不存在的單一律 404。

#### POST `/pay/notify/mock`(免登入)

模擬通道的付款回呼。**只讀 `rechargeId`**,其餘欄位(狀態、金額)一律忽略,付款結果以回頭查單為準。

```json
{ "rechargeId": "3f0c..." }
```

| 情況 | 回應 |
|------|------|
| 已入帳 / 尚未付款 / 本地查無此單 | 200 `success`(通道停止重送) |
| 向通道查單失敗 | 502(通道稍後重送) |

#### POST `/mock-channel/pay?rechargeId=X&callback=ONCE|TWICE|DROP`(免登入,開發用)

扮演「使用者在通道付款」與「通道送回呼」。`callback` 決定回呼送一次、兩次或不送;回呼在行程內直接呼叫,不發 HTTP。
付款期限已過或通道查無此付款 → 400。只在 `app.pay.channel=mock`(預設)時存在。

---

### 3.6 會計對帳 API

授權見 2.7.6。分頁參數同 3.1(`page` ≥ 1、`size` 1~20)。日期 `from` / `to` 為 `yyyy-MM-dd`,起訖日都包含在內。

#### GET `/admin/transactions/get_all_transactions`

| 參數 | 說明 |
|------|------|
| type | `DEBIT` / `RECHARGE`,選填 |
| userId | 選填 |
| from / to | 選填 |

**Response 200 OK:**

```json
{
  "records": [
    {
      "transactionId": "a1b2...",
      "userId": "alice",
      "type": "RECHARGE",
      "amount": 500,
      "closingBalance": 5500,
      "orderId": null,
      "rechargeId": "3f0c...",
      "createdBy": "alice",
      "createdAt": "2026-10-08 10:01:00"
    }
  ],
  "page": 1, "size": 10, "total": 1, "totalPages": 1
}
```

- `amount` 帶正負號:儲值為正、扣款為負
- 扣款帶 `orderId`,儲值帶 `rechargeId`(V12 之前的種子儲值紀錄為 null)
- 依 `createdAt` 由新到舊

#### GET `/admin/transactions/get_recharge_orders`

參數同上,`type` 改為 `status`(`WAITING` / `SUCCESS` / `CLOSED`)。回應的每筆同 3.5 儲值單(不含 `payInfo`)。

#### POST `/admin/transactions/sync_recharge_order?rechargeId=X`

人工對單。對 WAITING 或 CLOSED 的單重新向通道查詢,已付款即入帳,流水的 `createdBy` 記為發起的會計;
對 SUCCESS 的單不查通道、不異動。回應為對單後的儲值單。查無此單 → 404。

---

## 4. 資料庫設計

資料庫版本控制使用 Flyway，migration 檔案位於 `src/main/resources/db/migration/`。

### 4.1 ER 關聯圖

```
users (1) ──┬──< orders (N)          [created_by → user_id]
            ├──< order_items (N)     [user_id → user_id]
            ├──< transactions (N)    [user_id → user_id]
            ├──< recharge_orders (N) [user_id → user_id]
            ├──< notifications (N)   [user_id → user_id]
            └──< order_item_idempotency_keys (N)  [user_id → user_id, CASCADE]

stores (1) ──┬──< orders (N)         [store_id → store_id]
             └──< menus (N)          [store_id → store_id]

orders (1) ──┬──< order_items (N)    [order_id → order_id]
             └──< transactions (N)   [order_id → order_id, nullable, RESTRICT]

menus (1) ──< order_items (N)        [menu_id → menu_id]

recharge_orders (1) ──< transactions (0..1)  [recharge_id → recharge_id, nullable, UNIQUE, RESTRICT]
```

### 4.2 資料表定義

#### users - 使用者

| 欄位 | 型別 | PK | NOT NULL | 說明 |
|------|------|----|----------|------|
| user_id | VARCHAR(20) | Y | Y | 使用者帳號 |
| user_name | VARCHAR(20) | | Y | 使用者名稱 |
| password | VARCHAR(256) | | Y | BCrypt 雜湊密碼 |
| balance | BIGINT | | Y | 帳戶餘額 (DEFAULT 0)，扣款使用 CAS 模式 |
| created_at | DATETIME | | Y | 建立時間 (DEFAULT CURRENT_TIMESTAMP) |
| updated_at | DATETIME | | Y | 更新時間 (ON UPDATE CURRENT_TIMESTAMP) |

#### stores - 店家

| 欄位 | 型別 | PK | NOT NULL | 說明 |
|------|------|----|----------|------|
| store_id | VARCHAR(20) | Y | Y | 店家 ID |
| store_name | VARCHAR(50) | | Y | 店家名稱 |
| phone | VARCHAR(20) | | | 電話 |
| address | VARCHAR(100) | | | 地址 |
| min_order_amount | INT | | Y | 最低訂購金額 |
| created_at | DATETIME | | Y | 建立時間 |
| updated_at | DATETIME | | Y | 更新時間 |

#### menus - 店家菜單

| 欄位 | 型別 | PK | NOT NULL | 說明 |
|------|------|----|----------|------|
| menu_id | INT AUTO_INCREMENT | Y | Y | 菜單項目 ID |
| store_id | VARCHAR(20) | | Y | FK → stores |
| product_name | VARCHAR(50) | | Y | 商品名稱 |
| unit_price | INT | | Y | 單價 |
| is_available | TINYINT(1) | | Y | 是否供應中: 1=是, 0=否 |
| created_at | DATETIME | | Y | 建立時間 |
| updated_at | DATETIME | | Y | 更新時間 |

#### orders - 團購訂單

| 欄位 | 型別 | PK | NOT NULL | 說明 |
|------|------|----|----------|------|
| order_id | VARCHAR(36) | Y | Y | UUID |
| store_id | VARCHAR(20) | | Y | FK → stores |
| created_by | VARCHAR(20) | | Y | FK → users，開團者 |
| order_name | VARCHAR(45) | | Y | 訂單名稱 |
| status | VARCHAR(20) | | Y | OPEN, CLOSED, SETTLED, CANCELLED, FAILED (DEFAULT 'OPEN') |
| deadline | DATETIME | | Y | 訂單截止時間 |
| created_at | DATETIME | | Y | 建立時間 |
| updated_at | DATETIME | | Y | 更新時間 |

訂單總金額不再儲存於欄位中，改由 `SUM(order_items.subtotal)` 即時計算。

#### order_items - 訂單品項

| 欄位 | 型別 | PK | NOT NULL | 說明 |
|------|------|----|----------|------|
| item_id | INT AUTO_INCREMENT | Y | Y | 品項 ID |
| order_id | VARCHAR(36) | | Y | FK → orders |
| user_id | VARCHAR(20) | | Y | FK → users，點餐者 |
| menu_id | INT | | Y | FK → menus，關聯菜單項目 |
| product_name | VARCHAR(50) | | Y | 下單當下的品名快照 |
| unit_price | INT | | Y | 下單當下的單價快照 |
| quantity | INT | | Y | 數量 (預設 1) |
| subtotal | INT (GENERATED) | | Y | 小計，自動計算 `unit_price * quantity` |
| created_at | DATETIME | | Y | 建立時間 |
| updated_at | DATETIME | | Y | 更新時間 |

設計要點:
- `menu_id` 確保下單品項必須來自菜單，防止任意輸入
- `product_name` + `unit_price` 為下單當下的快照，菜單改價不影響歷史訂單
- `subtotal` 為 STORED generated column，由資料庫自動計算

#### transactions - 交易紀錄

| 欄位 | 型別 | PK | NOT NULL | 說明 |
|------|------|----|----------|------|
| transaction_id | VARCHAR(36) | Y | Y | UUID |
| user_id | VARCHAR(20) | | Y | FK → users (RESTRICT) |
| order_id | VARCHAR(36) | | | FK → orders (RESTRICT)，nullable，儲值時為 NULL |
| recharge_id | VARCHAR(36) | | | FK → recharge_orders (RESTRICT)，nullable，**UNIQUE**，儲值時為來源儲值單、扣款時為 NULL |
| amount | INT | | Y | 交易金額 (正數) |
| closing_balance | INT | | Y | 交易後餘額 |
| type | VARCHAR(20) | | Y | DEBIT(扣款), RECHARGE(儲值) |
| created_at | DATETIME | | Y | 交易時間 |
| created_by | VARCHAR(20) | | Y | 操作者 |

索引: `(user_id, created_at DESC)` 複合索引，加速交易紀錄查詢。

`recharge_id` 的 UNIQUE 是條件式入帳之外的第二道防線:即使入帳邏輯日後被改壞,同一筆儲值單也寫不出第二筆流水。MySQL 的 UNIQUE 允許多個 NULL,扣款紀錄不受影響。

#### recharge_orders - 儲值單 (V12)

| 欄位 | 型別 | PK | NOT NULL | 說明 |
|------|------|----|----------|------|
| recharge_id | VARCHAR(36) | Y | Y | UUID,同時作為送給付款通道的商戶單號 |
| user_id | VARCHAR(20) | | Y | FK → users (RESTRICT) |
| amount | INT | | Y | 儲值金額 (1 ~ 50000) |
| status | VARCHAR(20) | | Y | WAITING / SUCCESS / CLOSED |
| expire_at | DATETIME | | Y | 本地過期時間(建立 + 15 分鐘),晚於通道付款期限 |
| paid_at | DATETIME | | | 入帳時間 |
| created_at | DATETIME | | Y | 建立時間 |
| updated_at | DATETIME | | Y | 更新時間 |

索引: `(status, created_at)` 供主動查單、`(status, expire_at)` 供過期關單、`(user_id, created_at)` 供依使用者查詢。

#### notifications - 站內通知(V11)

| 欄位 | 型別 | PK | NOT NULL | 說明 |
|------|------|----|----------|------|
| notification_id | VARCHAR(36) | Y | Y | UUID |
| user_id | VARCHAR(20) | | Y | 收件人,FK → users (RESTRICT) |
| order_id | VARCHAR(36) | | | 相關訂單;**不加外鍵**,通知是歷史紀錄,不擋訂單的任何操作 |
| type | VARCHAR(30) | | Y | 見「列舉定義 NotificationType」 |
| content | VARCHAR(255) | | Y | 寫入當下的完整訊息,之後改文案不影響歷史通知 |
| dedup_key | VARCHAR(64) | | | 只有需要去重的類型才填(自動重試用完 = `ABANDONED:{orderId}`),其餘為 NULL |
| read_at | DATETIME | | | NULL = 未讀 |
| created_at | DATETIME(3) | | Y | 毫秒精度:同一次結算寫入多則,未讀排序才穩定 |

約束與索引:
- `UNIQUE(user_id, dedup_key)`:同一收件人、同一個去重鍵只能有一則。MySQL 的 UNIQUE 允許多個 NULL,所以不需要去重的通知(例如每次結算失敗)不受影響
- `(user_id, read_at, created_at)`:查未讀時 `user_id = ? AND read_at IS NULL` 之後,`created_at` 已排好序

#### order_item_idempotency_keys - 下單的 Idempotency-Key 記錄

| 欄位 | 型別 | PK | NOT NULL | 說明 |
|------|------|----|----------|------|
| id | BIGINT AUTO_INCREMENT | Y | Y | |
| user_id | VARCHAR(20) | | Y | FK → users (CASCADE) |
| idempotency_key | VARCHAR(64) | | Y | client 帶來的 key,`ascii_bin`(區分大小寫) |
| item_id | INT | | | 第一次寫入的品項,與品項同一交易寫入。不設 FK,品項被刪除後仍保留 |
| created_at | DATETIME | | Y | 建立時間 (DEFAULT CURRENT_TIMESTAMP),清理依據 |

索引: `UNIQUE (user_id, idempotency_key)`;`(created_at)` 供清理使用。保存至少 24 小時(見 7.2「下單的 Idempotency-Key」)。

---

## 5. 列舉定義

### OrderStatus

| 名稱 | 說明 | 可下單/改單 | 可取消 | 可扣款 |
|------|------|:---------:|:-----:|:-----:|
| OPEN | 開團中（deadline 前） | O | O | X |
| CLOSED | 已截止（deadline 到達） | X | O | O |
| SETTLED | 已結算（扣款完成） | X | X | X |
| CANCELLED | 已取消（團主主動取消） | X | X | X |
| FAILED | 結算失敗（餘額不足） | X | X | O (可重試) |

**狀態流轉：**

```
OPEN ──→ CLOSED ──→ SETTLED
  │         │
  │         ├─→ FAILED ──→ SETTLED (餘額補足後重試)
  │         │
  │         └─→ CANCELLED (截止後團主仍可取消)
  │
  └──→ CANCELLED (開團中團主主動取消)
```

| 轉換 | 觸發方式 |
|------|---------|
| OPEN → CLOSED | DelayQueue 在 deadline 到達時自動觸發 |
| OPEN → CANCELLED | 團主呼叫取消訂單 API 或 delete_user_order itemId="all" |
| CLOSED → SETTLED | 自動結算（DelayQueue 觸發 CLOSED 後立即嘗試扣款）；扣款途中發生餘額不足以外的錯誤時停在 CLOSED，由自動重試接續（見 7.3），重試用完則由管理員手動呼叫 pay_order |
| CLOSED → FAILED | 自動結算時有使用者餘額不足 |
| CLOSED → CANCELLED | 團主截止後仍可取消訂單 |
| FAILED → SETTLED | 手動呼叫 pay_order API 重試 |

### TradeType

| 名稱 | 說明 |
|------|------|
| DEBIT | 扣款 |
| RECHARGE | 儲值 |

### RechargeStatus

| 名稱 | 說明 |
|------|------|
| WAITING | 等待付款 |
| SUCCESS | 已入帳 |
| CLOSED | 已關閉(過期且最後一次查單仍未付款,或通道建立付款失敗) |

### NotificationType

| 名稱 | 收件人 | 推播 result |
|------|--------|------------|
| SETTLEMENT_SUCCEEDED | 結算成功:參與者(團主除外) | SETTLED |
| SETTLEMENT_SUCCEEDED_OWNER | 結算成功:團主(不論是否參與;有參與時附本人金額與餘額) | SETTLED |
| SETTLEMENT_INSUFFICIENT | 結算失敗:餘額不足的參與者(團主除外) | FAILED |
| SETTLEMENT_BLOCKED | 結算失敗:餘額足夠的參與者(團主除外),告知金額仍凍結 | FAILED |
| SETTLEMENT_FAILED_OWNER | 結算失敗:團主,列出所有餘額不足者 | FAILED |
| SETTLEMENT_ABANDONED | 自動重試用完:團主與 `SUPER_ADMIN`、`CUSTOMER_SERVICE` | ERROR |

---

## 6. 專案結構

```
src/main/java/com/example/orderSystem/
├── OrderSystemApplication.java          # @SpringBootApplication + @MapperScan
├── aspect/
│   └── ApiAccessLogAspect.java          # AOP API 存取日誌 (切面)
├── config/
│   ├── MyBatisPlusConfig.java           # MyBatis-Plus 設定 (分頁插件等)
│   ├── SecurityConfig.java              # Spring Security + JWT Filter 設定
│   └── WebSocketConfig.java             # WebSocket STOMP 設定
├── security/
│   └── JwtAuthenticationFilter.java     # JWT 驗證 Filter (OncePerRequestFilter)
├── controller/
│   ├── AuthController.java              # 認證 API (login/logout/refresh)
│   ├── OrderController.java             # 訂單 API
│   └── UserController.java              # 使用者 API
├── service/
│   ├── AuthService.java                 # 認證業務邏輯
│   ├── NotificationService.java         # WebSocket 通知推送
│   ├── OrderService.java                # 訂單業務邏輯
│   ├── PaymentService.java              # 結算扣款邏輯
│   ├── TokenRedisService.java           # Redis Token 黑名單管理
│   └── UserService.java                 # 使用者業務邏輯
├── mapper/
│   ├── UserMapper.java                  # extends BaseMapper<User> + 自訂 XML
│   ├── StoreMapper.java                 # extends BaseMapper<Store>
│   ├── MenuMapper.java                  # extends BaseMapper<Menu>
│   ├── OrderMapper.java                 # extends BaseMapper<Order> + 自訂 XML
│   ├── OrderItemMapper.java             # extends BaseMapper<OrderItem> + 自訂 XML
│   └── TransactionMapper.java           # extends BaseMapper<Transaction>
├── entity/
│   ├── User.java
│   ├── Store.java
│   ├── Menu.java
│   ├── Order.java
│   ├── OrderItem.java
│   └── Transaction.java
├── dto/
│   ├── request/                         # 請求 DTO (@Valid)
│   │   ├── LoginRequest.java
│   │   ├── RefreshRequest.java
│   │   ├── CreateOrderRequest.java
│   │   ├── CreateOrderItemRequest.java
│   │   └── DeleteOrderItemRequest.java
│   ├── response/                        # 回應 DTO
│   │   ├── LoginResponse.java
│   │   ├── RefreshResponse.java
│   │   ├── OrderDetailResponse.java
│   │   ├── OrderItemResponse.java
│   │   └── TransactionResponse.java
│   └── websocket/                       # WebSocket 訊息 DTO
│       ├── BalanceMessage.java
│       └── SettlementMessage.java
├── enums/
│   ├── OrderStatus.java
│   └── TradeType.java
├── exception/
│   ├── GlobalExceptionHandler.java      # @ControllerAdvice
│   ├── AuthenticationException.java
│   ├── ConflictException.java
│   ├── ResourceNotFoundException.java
│   ├── InsufficientBalanceException.java
│   └── ForbiddenException.java
├── scheduler/
│   ├── OrderSettlementTask.java         # DelayQueue 任務 (implements Delayed)
│   ├── OrderSettlementConsumer.java     # 背景執行緒，消費到期任務
│   └── OrderSettlementQueue.java        # DelayQueue 管理 (新增/移除/重啟恢復)
└── util/
    ├── JwtUtils.java                    # JWT 簽發/驗證
    ├── BcryptUtils.java                 # BCrypt 雜湊
    └── PasswordUtils.java              # RSA 金鑰載入

src/main/resources/
├── application.properties               # 應用設定 (含金鑰路徑)
├── application-dev.properties           # 開發環境設定
├── mapper/                              # MyBatis XML Mapper
│   ├── UserMapper.xml                   # 使用者相關查詢
│   ├── OrderMapper.xml                  # 複雜 JOIN 查詢
│   └── OrderItemMapper.xml              # 品項相關查詢
└── db/migration/
    ├── V1__init_schema.sql              # Flyway 初始 Schema + Seed Data
    ├── V2__schema_updates.sql           # balance, refresh_tokens, status/type VARCHAR, FK
    └── V3__fix_seed_passwords.sql       # 修復種子資料密碼

src/test/java/com/example/orderSystem/   # 測試目錄
├── aspect/                              # AOP 測試
├── controller/
│   ├── AuthControllerTest.java
│   ├── OrderControllerTest.java
│   └── UserControllerTest.java
├── service/
│   └── OrderSettleIntegrationTest.java
└── resources/
    └── application-test.properties

../key/                                  # 金鑰目錄 (專案外，不納入版控)
├── private_key.pem
├── public_key.pem
├── password_private.key
└── password_public.key
```

---

## 7. 核心業務流程

### 7.1 團購訂單生命週期

```
[團主開團]        [會員下單/改單]       [deadline 到達]       [結算結果]
create_order  →  create_user_order  →  DelayQueue 觸發  →  扣款成功/失敗
status=OPEN      檢查餘額                status=CLOSED       SETTLED / FAILED
                 即時同步(WS)            自動嘗試扣款
                                        通知用戶(WS)
```

**完整狀態流轉：**

```
                  團主取消
            ┌───────────────→ CANCELLED
            │                     ↑
 建立訂單 → OPEN ──── deadline 到達 ──→ CLOSED ──→ 自動扣款
            │    (DelayQueue 觸發)         │
            │                              ├── 全員餘額足夠 → SETTLED ✓
            │                              ├── 有人餘額不足 → FAILED
            │                              │                   │
            │                              │ pay_order 重試 ───┘
            │                              └── 團主取消 → CANCELLED
            │
            │  deadline 前可進行：
            ├── create_user_order (下單，WS 即時同步)
            └── delete_user_order (刪除品項)
```

### 7.2 帳戶餘額定義

系統中有兩種餘額，用途不同：

| 名稱 | 定義 | 儲存方式 | 何時變動 |
|------|------|---------|---------|
| **實際餘額** (`balance`) | 帳戶餘額 | `users.balance` 欄位 | 儲值、扣款成功時（CAS UPDATE） |
| **可用餘額** (`available_balance`) | 實際餘額扣除尚未結算的凍結金額 | 不存 DB，即時計算 | 下單、刪除品項、結算時 |

**可用餘額計算公式：**

```sql
available_balance = users.balance - SUM(OPEN、CLOSED 和 FAILED 訂單中該使用者的 order_items.subtotal)
```

**使用場景：**

| 場景 | 用哪個 |
|------|--------|
| 下單時檢查餘額是否足夠 | 可用餘額 |
| 結算扣款時 CAS 更新 users.balance | 實際餘額 |
| WebSocket 推送餘額更新 | 可用餘額 |
| 查詢帳戶餘額 (`get_user_account`) | 回傳兩者 |

> CLOSED 與 FAILED 訂單的金額也要凍結：CLOSED 是已截止、正在扣款；FAILED 是尚未扣款但仍可能重試結算。兩者的錢都還在 `users.balance` 裡，不凍結就會被拿去別的團重複下單。

**`get_user_account` 回應格式：**

```json
{
  "balance": 5000,
  "availableBalance": 4840
}
```

#### 併發下單的凍結不變式

**不變式：任一時刻，同一使用者的凍結總額不得超過其實際餘額**（即 `available_balance >= 0`）。

**為什麼單純檢查會破：** 「算可用餘額」與「寫入 `order_items`」之間若沒有序列化，就是 check-then-act。兩個併發請求會讀到同一份可用餘額而雙雙放行 —— 餘額 100、兩筆各 70 同時進入，結果凍結 140、`available_balance` 變 -40。此時結算仍會被 CAS 擋下（訂單轉 FAILED、實際餘額不會被超扣），但凍結不變式已經破了，使用者會看到負的可用餘額。

**作法：以 `users` 行鎖序列化**

```sql
SELECT * FROM users WHERE user_id = ? FOR UPDATE   -- UserMapper.selectForUpdate
```

- 凍結金額是 `order_items` 上的 SUM，沒有單一實體可以鎖；因此改鎖 `users` 那一行 —— 鎖的對象不必是要保護的資料，只要是所有寫入者都必經的同一個點即可。
- 鎖必須在**讀可用餘額之前**取得，並持有到交易 commit 才釋放。同一使用者的下單因此排隊，不同使用者之間互不阻塞。

**隔離等級必須降到 READ_COMMITTED**

`createUserOrder` 標註 `@Transactional(isolation = Isolation.READ_COMMITTED)`。MySQL 預設的 REPEATABLE READ 下，交易內第一個「一般 SELECT」就固定了快照；只要鎖之前有任何一般 SELECT，`SELECT ... FOR UPDATE` 雖是當前讀、拿得到鎖，但後續計算凍結金額的一般 SELECT 仍會讀到舊快照、看不見對手剛寫入的品項 —— 鎖等於白加。READ_COMMITTED 下每個 SELECT 都讀最新已提交資料，鎖才真的生效。

**餘額通知延到 commit 之後才送**

下單成功的 WebSocket 推送改為發佈 `BalanceChangedEvent`，由 `BalanceChangeNotifier` 以 `@TransactionalEventListener(AFTER_COMMIT)` 送出。兩個理由：交易若回滾，使用者不該收到「下單成功」；推播也不該被算進持鎖時間。

#### 下單的 Idempotency-Key

請求送達、回應卻遺失時,client 只能重送;伺服器若把重送當成新的下單,就會多寫一筆品項、結算時多扣一次款。client 為每一次下單意圖產生一個 `Idempotency-Key`,重送沿用同一個值,伺服器以 `(user_id, key)` 保存第一次**成功**的結果,重送時回傳同一個 `itemId`。

- **key 與品項同一交易寫入**:下單失敗時一起回滾,不留記錄,client 用同一個 key 重試會重新執行。
- **回放不重新驗證**:命中已提交的 key 就直接回傳,不再檢查訂單狀態、截止時間與餘額;品項之後被刪除也一樣回傳原 `itemId`。
- **同一 key 併發**:後到者在 `users` 行鎖上等待;先到者成功就回放,失敗就重新執行,不回 `409`。
- **先鎖 users,再「先查、最後寫入」key**:同一使用者的請求都在 `users` 行鎖排隊,所以查詢 key 與最後寫入 key 之間不會有同一使用者的其他請求插進來,「先查再寫」不構成 check-then-act;`UNIQUE (user_id, idempotency_key)` 仍保留作為最後一道防線。任何寫入 key 的路徑都必須先鎖 `users`。
- **為什麼不能用唯一索引當鎖(先插入 key 再鎖 users)**:key 表的 `user_id` 有 FK,`INSERT` 會先對 `users` 那一列加共享鎖做 FK 檢查,之後才檢查唯一鍵。在 key 上等待的請求因此帶著 `users` 的共享鎖,擋住先到者接下來的 `FOR UPDATE`,兩邊互等成死鎖(實作時以確定性實驗重現)。
- **保存至少 24 小時**:`IdempotencyKeyCleanupJob` 每小時整點分批刪除超過 24 小時的記錄,所以一筆記錄實際存在 24 到 25 小時;被刪除後同一 key 視為新的下單。排程由 `SchedulingConfig` 啟用,不受自動結算的開關 `app.scheduler.enabled` 影響。

### 7.3 自動結算流程 (DelayQueue + @Transactional)

```
1. 建單時：將 (orderId, deadline) 放入 DelayQueue
2. 背景執行緒阻塞等待 DelayQueue
3. Deadline 到達，任務彈出：
   a. 條件式更新訂單狀態 OPEN → CLOSED（若已是 CLOSED，代表上次扣款中斷，直接進入 b）
      affected_rows = 0 → 團主剛取消，本次結束，不扣款
   b. 搶下訂單狀態：UPDATE orders SET status='SETTLED' WHERE order_id=? AND status IN ('CLOSED','FAILED')
      affected_rows = 0 → 別人已先結算，本次結束
   c. 按 user_id 分組加總 order_items.subtotal
   d. 逐一對每位使用者執行 CAS 扣款：UPDATE users SET balance = balance - ? WHERE user_id = ? AND balance >= ?
   e. affected_rows = 1 → 成功，讀取新 balance，寫入 transactions (type='DEBIT')
      affected_rows = 0 → 記下此人，繼續扣下一位
   f. 全部成功 → 同一個交易寫入結算成功通知 → commit，狀態 = SETTLED
   g. 有人不足 → rollback 所有扣款；另一個交易條件式把狀態改為 FAILED 並寫入失敗通知
4. commit 之後透過 WebSocket 推送剛寫入的通知（盡力送達，見 7.5）
5. 應用重啟時：從 DB 撈 status=OPEN 的訂單，重新放入 DelayQueue
```

#### 結算重試

步驟 3 若發生餘額不足以外的錯誤（例如 DB 連線中斷），扣款交易 rollback，但 3a 的 CLOSED 已寫入，訂單會停在 CLOSED。排程會把訂單重新排入佇列，再跑一次步驟 3，並從 3b 接著扣款：

| 項目 | 規則 |
|------|------|
| 重試間隔 | 依序 1、2、4、8、16 秒（每次加倍） |
| 重試上限 | 5 次；次數記在 Redis hash `{order:settlement}:retries`，結算正常結束即清除 |
| 用完之後 | 不再自動重試，訂單停在 CLOSED（金額仍凍結），通知團主與 `SUPER_ADMIN`、`CUSTOMER_SERVICE` 角色的使用者（同一人只通知一次），由管理員手動呼叫 pay_order。通知先記在待通知集合，寫入站內通知成功才移除，失敗下一輪再送；重送時已寫入的收件人由 `UNIQUE(user_id, dedup_key)` 擋下、不再推播。訂單若已是 SETTLED／FAILED／CANCELLED 則不通知 |
| 不重試的情況 | 餘額不足造成的 FAILED 不自動重試，只能手動 pay_order |

#### 認領與租約

多台機器共用同一份排程。認領若只是「讀出到期訂單、再從佇列刪掉」，認領的機器在結算途中當掉（程序被殺、部署重啟）時，訂單已經不在佇列裡，重試也接不住，就再也沒有人處理。因此認領時不刪除，而是搬進「處理中」並掛上租約，做完才移除：

| Redis key | 型別 | member / score |
|-----------|------|----------------|
| `{order:settlement}:queue` | Sorted Set | orderId / 截止時間（epoch millis） |
| `{order:settlement}:processing` | Sorted Set | orderId / 租約到期時間（認領時間 + 60 秒） |
| `{order:settlement}:retries` | Hash | orderId / 已重試次數 |
| `{order:settlement}:abandoned` | Set | 重試次數用完、尚未通知成功的 orderId |

key 都帶 `{order:settlement}` hash tag：Lua 腳本一次操作多個 key，在 Redis Cluster 必須落在同一個 slot。

| 動作 | 行為 |
|------|------|
| 認領 | Lua 腳本 `scripts/settlement-claim.lua`：取出截止時間已到的訂單（一次最多 10 筆，由早到晚），從 queue 搬到 processing。腳本執行期間 Redis 不插入其他命令，多台同時認領時各自拿到的訂單不重疊 |
| 確認完成 | `scripts/settlement-ack.lua`：結算正常結束（扣款成功、餘額不足轉 FAILED、已被他人結算、訂單已取消）→ 移出 processing，清除重試次數。**只有 processing 中的租約時間仍等於自己認領時寫入的值才動作**（見下方說明）；確認本身失敗只記 log，不當成結算失敗 |
| 例外重試 | `scripts/settlement-retry.lua`：同樣先驗證租約，再依上表的間隔放回 queue 並移出 processing（同一支腳本內完成）；用完則移出 processing、放進待通知集合 |
| 回收 | `scripts/settlement-reclaim.lua`：每輪認領前執行，把 processing 中租約已到期的訂單放回 queue（立即到期）。每次回收計入重試次數，與例外重試共用 5 次上限；用完則不放回，放進待通知集合 |
| 通知 | 每輪結尾逐筆從待通知集合 `SREM`，移除成功的實例才通知（多台不重複通知）；通知失敗就放回 |
| 取消／刪除全部品項 | 從 queue 與 processing 一併移除 |

語意因此是「至少執行一次」：租約到期時原機器可能還在處理，另一台會接手重跑同一張單。重跑是安全的，扣款只會發生一次（見下方「同一張單只能扣一次」與「訂單狀態一律條件式寫入」）；搶輸的一方安靜跳過，不會再發結算通知。租約必須大於一批（10 筆）的處理時間，否則後段訂單還沒輪到就會被別人接手、多做白工。

**為什麼確認與重試要驗證租約：** 原機器與接手者同時結算時，原機器可能在 OPEN → CLOSED 搶輸而正常返回，此時訂單正由接手者處理、狀態是 CLOSED。原機器若照常確認，會刪掉接手者的處理中紀錄；接手者隨後當掉，訂單就不在任何集合裡。租約時間就是「這筆現在歸誰」的憑據。

#### 已知缺口

| 情況 | 結果 | 目前處理 |
|------|------|---------|
| 已從待通知集合取出、站內通知寫入前機器當掉 | 訂單停在 OPEN 或 CLOSED，沒有人收到通知 | 無（窗口只有一次寫入的時間） |
| 結算在 OPEN → CLOSED 之前就持續失敗，直到放棄 | 訂單停在 OPEN，截止後仍可能被下單 | 無 |
| 認領腳本上線前就已經遺失的訂單 | 截止已過、狀態仍為 OPEN／CLOSED，不在任何佇列中 | 由管理員查詢後手動 pay_order |

#### 同一張單只能扣一次

自動重試與團主手動 pay_order 可能同時結算同一張單。若只是「先讀狀態、再決定扣不扣」，兩邊都會讀到 CLOSED 而各扣一次。因此扣款交易的第一步是條件式 UPDATE 搶下訂單狀態（3b），和餘額的 CAS 是同一個概念：只有 `affected_rows = 1` 的那個請求能往下扣款；另一個拿到 0，pay_order 回 409，自動結算則視為已完成。扣款失敗 rollback 時，搶下的狀態也一起退回。

#### 訂單狀態一律條件式寫入

同樣的問題不只發生在扣款。凡是「先讀狀態、判斷、再用 `updateById` 整筆覆寫」的寫法，讀與寫之間狀態都可能被別的請求改掉，覆寫就會蓋掉對方的結果。例如團主讀到 CLOSED 準備取消，這時結算成功變成 SETTLED，取消又把它蓋成 CANCELLED —— 錢扣了、單卻被取消。

因此訂單狀態的轉換一律透過 `OrderMapper.updateStatusIfIn(orderId, 新狀態, 允許的舊狀態)`：

```sql
UPDATE orders SET status = ? WHERE order_id = ? AND status IN (...)
```

| 轉換 | 允許的舊狀態 | affected_rows = 0 時 |
|------|------------|--------------------|
| 截止結算 OPEN → CLOSED | OPEN | 跳過，不扣款 |
| 扣款搶狀態 → SETTLED | CLOSED、FAILED | pay_order 回 409；自動結算視為已完成 |
| 取消訂單 → CANCELLED | OPEN、CLOSED | 回 409 |
| delete_user_order itemId="all" → CANCELLED | OPEN | 回 409 |

先讀出來的狀態只用來回傳較友善的錯誤訊息（例如 400「訂單尚未截止」），真正能不能寫入由 DB 在 UPDATE 當下決定。

### 7.4 WebSocket 即時通訊

**連線端點：** `ws://host:8591/ws`（STOMP over SockJS）

**頻道設計：**

| 頻道 (Topic) | 用途 | 推送對象 | 觸發時機 |
|-------------|------|---------|---------|
| `/user/queue/balance` | 帳戶餘額變動信號 | 當事人 | 下單、改單、刪除品項、扣款後 |
| `/user/queue/notification` | 系統通知 | 當事人 | 扣款結果、訂單狀態變更 |

> 訂單品項的異動（新增/刪除）不廣播給所有人，僅推送當事人的餘額變動信號。訂單明細由前端呼叫 `GET /order/get_order_detail` 主動查詢。

**餘額變動信號格式：**

```json
{
  "type": "BALANCE_CHANGED",
  "reason": "下單：珍珠奶茶(大) x1"
}
```

只通知「餘額變了」，不帶數字。前端收到後呼叫 `GET /order/get_user_account` 取得最新的 `balance` 與 `availableBalance`。Redis Pub/Sub 不保證送達順序，若訊息帶數字，較舊的值可能晚到而蓋掉較新的值；重新查詢拿到的一定是 DB 當下的值。所有餘額推播都經由 `BalanceChangedEvent` → `BalanceChangeNotifier` 送出。

**結算通知訊息格式：**（成功、失敗、自動重試用完共用；內容即站內通知的 `content`）

```json
{
  "type": "SETTLEMENT",
  "notificationId": "5f0c…",
  "orderId": "ord-002",
  "result": "FAILED",
  "detail": "「下午茶飲料團」結算失敗:你的餘額不足 55 元,請儲值後聯繫團主重新結算"
}
```

`result` 依通知類型對應為 `SETTLED`／`FAILED`／`ERROR`（見「列舉定義 NotificationType」）。`notificationId` 讓前端和 `get_unread_notifications` 的結果去重。

### 7.5 結算通知:站內通知 + 盡力推播

Redis Pub/Sub 不保存訊息,收件人剛好離線或正在重連時,推播就消失了。因此結算通知先寫進 `notifications`,推播只負責盡力送達,收件人上線時用 `GET /user/get_unread_notifications` 補齊。

**通知和它描述的狀態變化寫在同一個交易**,兩者一起成立或一起回滾:

| 結果 | 寫在哪個交易 | 為什麼不能交易後再寫 |
|------|------------|------------------|
| 結算成功 | 扣款交易(SETTLED + 扣款 + transactions) | commit 後、寫入前當掉,扣了款卻沒有通知 |
| 餘額不足 | 「條件式改為 FAILED」的交易 | 同上;條件不成立(已被別人結算)時也不能發「結算失敗」 |
| 自動重試用完 | 沒有對應的狀態變化 | 改用 `UNIQUE(user_id, dedup_key)` 讓重送不重複 |

- 每次結算失敗(含團主重試後再失敗)都是新的一則,不合併
- 團主同時是參與者時,只收團主版一則(團主版已含本人資訊)
- 推播在交易方法回傳之後才送,所以一定在 commit 之後;推播失敗只記 log
- 手動 `pay_order` 和自動結算走同一條路,通知行為一致

---

### 7.5 儲值流程

付款通道的回呼可能送兩次,也可能完全沒送到。**沒收到回呼不代表沒付款**:使用者可能已經付了,只是通知丟了(掉單)。
因此回呼、主動查單、過期關單、人工對單都只負責「問出付款結果」,入帳一律走同一個方法。

```
            入帳(回呼/主動查單/過期關單/人工對單)
  WAITING ─────────────────────────────────────▶ SUCCESS
     │                                              ▲
     │ 過期關單:最後查單仍未付款                     │ 僅人工對單
     ▼                                              │
  CLOSED ───────────────────────────────────────────┘
```

#### 入帳只發生一次

`RechargeCreditService.credit` 在同一個交易內:

1. `UPDATE recharge_orders SET status='SUCCESS', paid_at=? WHERE recharge_id=? AND status IN (...)`;`affected_rows = 0` → 直接返回
2. `UPDATE users SET balance = balance + ? WHERE user_id = ?`
3. 讀回新餘額,寫入 `transactions`(type='RECHARGE'、recharge_id、closing_balance)
4. 發布 `BalanceChangedEvent`,commit 後推播「餘額已變動」訊號(client 收到後重新查詢)

和結算搶訂單狀態(7.3)是同一個條件式寫入;自動路徑只允許從 WAITING 入帳,CLOSED → SUCCESS 只有人工對單能觸發。

#### 四個觸發來源

| 來源 | 對象 | 查到 PAID | 查到 WAITING / CLOSED / NOT_FOUND | 查單失敗 |
|------|------|-----------|-----------------------------------|---------|
| 回呼 | 回呼帶的單號 | 入帳 | 不動,回 200 | 回 502,通道重送 |
| 主動查單(每 30 秒) | WAITING 且建立於 10 分鐘內 | 入帳 | **不動** | 記 log,其他筆照跑 |
| 過期關單(每 60 秒) | WAITING 且已過 `expire_at` | 入帳,不關單 | 條件式關單 WAITING → CLOSED | 不關單,下一輪再試 |
| 人工對單(會計) | 指定單號 | 入帳(WAITING 或 CLOSED) | 不動 | 回 502 |

- 回呼的內容不採信,只取單號回頭查通道;偽造的回呼最多造成一次多餘的查單
- 主動查單查到「沒付」「查無此單」都不動:使用者可能下一秒才付款,判定沒付只交給過期關單
- 通道付款期限(10 分鐘)早於本地過期(15 分鐘):過期關單時通道已關閉付款入口,不可能再收款
- 通道回報的金額與儲值單不符時不入帳,只記錄錯誤,留待人工處理
- 查單在資料庫交易外執行,通道慢的時候不拖住 DB 連線與列鎖
- 多台機器同時跑排程會重複查單,重複入帳由條件式寫入與 UNIQUE 擋住

#### 建立儲值單:先寫本地、再建立通道付款

反過來的話,通道建好了、本地卻寫失敗,使用者付了錢會找不到可以入帳的單。這個順序最壞只會多一筆 CLOSED。

---

## 8. 測試規格

### 8.1 測試架構

| 層級 | 工具 | 資料庫 | 說明 |
|------|------|--------|------|
| Service 單元測試 | JUnit 5 + Mockito | Mock Mapper | 驗證業務邏輯，不碰 DB |
| Mapper 整合測試 | `@MybatisPlusTest` + Testcontainers | MySQL (Testcontainers) | 驗證 SQL 及 BaseMapper 操作，使用真實 MySQL |
| Controller 整合測試 | `@SpringBootTest` + MockMvc + Testcontainers | MySQL (Testcontainers) | 驗證 API 端點、認證、回應格式 |

### 8.2 認證模組測試

#### LoginService

| 測試案例 | 預期結果 |
|---------|---------|
| 正確帳號密碼登入 | 回傳 accessToken + refreshToken |
| 密碼錯誤 | 401，detail: "密碼錯誤" |
| 帳號不存在 | 401，detail: "密碼錯誤"（不揭露帳號是否存在） |
| 登出 | 200，Access Token 列入黑名單、Refresh Token 自 Redis 刪除 |
| 同一 IP 1 分鐘內第 6 次登入(L1) | 401「帳密錯誤」，即使密碼正確 |
| 同一 IP 對同一帳號第 6 次登入(L2) | 401；同帳號從其他 IP 不受影響；登入成功後歸零 |
| 20 個不受信任 IP 嘗試同一帳號後(L3) | 新 IP 401；曾成功登入的 IP 仍可登入 |
| 帳號大小寫不同、帳號不存在 | 照樣計數 |
| 帶偽造的 X-Forwarded-For | 仍以連線來源計數 |
| userId 超過 20 字元 | 400，不計數 |
| 限流元件存取 Redis 出錯 | fail-open，照常驗證密碼 |
| 使用已登出的 Refresh Token 換發 | 401 |
| 登出後舊 Access Token 在 15 分鐘內仍可使用 | 200（空窗期，設計如此） |
| Token 過期 | 401，detail: "Token Expired" |
| Authorization Header 缺失 | 401 |
| Authorization Header 格式錯誤 (非 Bearer) | 401 |

### 8.3 訂單模組測試

#### create_order

| 測試案例 | 預期結果 |
|---------|---------|
| 正常建立訂單 | 201，回傳 orderId + storeId，任務進入 DelayQueue |
| storeId 不存在 | 404 |
| 缺少必填欄位 (orderName / deadline) | 400 |
| deadline 在過去 | 400 |
| 未帶 Token | 401 |

#### create_user_order

| 測試案例 | 預期結果 |
|---------|---------|
| 正常下單 (status=OPEN) | 201，品項寫入 order_items，WebSocket 廣播更新 |
| 訂單不存在 | 404 |
| 訂單已截止 (status=CLOSED) | 400 |
| 訂單已結算 (status=SETTLED) | 400 |
| 訂單已取消 (status=CANCELLED) | 400 |
| menuId 不存在 | 404 |
| 菜單品項已下架 (is_available=0) | 400 |
| 餘額不足 | 400，detail: "餘額不足" |
| 同一使用者重複點相同品項 | 201，新增一筆 order_items（允許） |
| quantity <= 0 | 400 |
| 餘額只夠一筆：併發下兩筆同一張單 | 只有一筆成功，凍結不超過餘額 |
| 餘額夠兩筆：併發下兩筆 | 兩筆都成功（鎖不得誤殺） |
| 同一人同時在兩張不同的團下單 | 凍結不變式仍成立 |
| 回應 | 201,body 含新品項的 `itemId` |
| 帶 key 重送 | 201,同一 `itemId`,`Idempotent-Replayed: true`,不新增品項 |
| 帶 key 成功後訂單截止 / 品項被刪 / body 不同,再重送 | 仍回放第一次的 `itemId` |
| key 格式不合法(超過 64 字、含空白) | 400,不寫入 |
| key 大小寫不同、不同使用者用同一 key | 各自寫入,非回放 |
| 帶 key 但下單失敗(餘額不足、訂單不存在) | 不留 key;同 key 重試會重新執行 |
| 同 key 兩個請求同時抵達 | 只寫入一筆,兩者 `itemId` 相同,恰一個是回放 |
| 先到者持有 key 時 rollback / commit | 後到者重新執行 / 回放先到者的 `itemId` |
| key 記錄超過 24 小時被清理後再用同一 key | 視為新的下單 |

#### delete_user_order

| 測試案例 | 預期結果 |
|---------|---------|
| 一般使用者刪除自己的品項 (OPEN) | 200，WebSocket 廣播更新 |
| 一般使用者刪除別人的品項 | 403 |
| 開團者刪除團內任意品項 | 200 |
| 開團者刪除別人開的團的品項 | 403 |
| 客服或超管刪除任何品項 | 200 |
| itemId="all"，開團者刪除整筆訂單 | 200，狀態 → CANCELLED，DelayQueue 任務移除 |
| itemId="all"，非開團者且無客服/超管角色 | 403 |
| 訂單非 OPEN 狀態時刪除 | 400 |
| itemId="all"，檢查後狀態被結算改掉 | 409，不移除排程 |

#### cancel_order

| 測試案例 | 預期結果 |
|---------|---------|
| 團主取消 OPEN / CLOSED 訂單 | 200，狀態 → CANCELLED，排程移除 |
| 讀到 CLOSED 後，寫入前已被結算 | 409，狀態維持 SETTLED |
| 取消與扣款同時發生 | 結果只能是「SETTLED 且已扣款」或「CANCELLED 且未扣款」 |
| 截止結算與取消同時發生（OPEN） | 同上，結算不可把 CANCELLED 蓋回 CLOSED |

#### get_order_detail

| 測試案例 | 預期結果 |
|---------|---------|
| 正常查詢 | 200，回傳訂單資訊 + orderItems 列表 + createdAt |
| orderId 不存在 | 404 |
| 訂單無品項 | 200，orderItems 為空陣列 |

#### pay_order (手動重試)

| 測試案例 | 預期結果 |
|---------|---------|
| FAILED 狀態，餘額已補足 | 200，狀態 → SETTLED，WebSocket 推送通知 |
| CLOSED 狀態，正常扣款 | 200，狀態 → SETTLED |
| 訂單不存在 | 404 |
| 訂單已結算 (status=SETTLED) | 409，detail: "該訂單已結算，無法進行付款" |
| 訂單仍開團中 (status=OPEN) | 400，detail: "訂單尚未截止" |
| 訂單已取消 (status=CANCELLED) | 400 |
| 其中一位使用者餘額不足 | 400，狀態 → FAILED，不扣任何人 |
| 多位使用者餘額不足 | 400，`detail` 列出所有不足者；不足者、足夠者、團主各收到對應的失敗通知 |
| 正常扣款 | 參與者與團主都有結算成功通知 |
| 訂單內無品項 | 400 |
| 扣款後驗證 users.balance 正確 | balance = 原餘額 - SUM(subtotal) |
| 扣款後驗證訂單狀態 = SETTLED | status = 'SETTLED' |
| 同一張 CLOSED 訂單同時送兩次 pay_order | 只扣一次款，另一次 409 |
| 自動重試與手動 pay_order 同時結算 | 只扣一次款，交易紀錄只有一筆 |

### 8.4 使用者模組測試

#### get_user_transaction_record

| 測試案例 | 預期結果 |
|---------|---------|
| 有交易紀錄的使用者 | 200，RECHARGE 為正數，DEBIT 為負數 |
| 無交易紀錄的使用者 | 200，空陣列 |
| 未帶 Token | 401 |

#### get_unread_notifications

| 測試案例 | 預期結果 |
|---------|---------|
| 有已讀、未讀與別人的通知 | 200，只回自己的未讀，新的在前 |
| size 超過 20 | 400 |
| 未帶 Token | 401 |

#### read_notification

| 測試案例 | 預期結果 |
|---------|---------|
| 標自己的未讀通知 | 200，之後查未讀不含該則 |
| 重複標記 | 200 |
| 標別人的通知 | 404，對方仍為未讀 |
| 通知不存在 | 404 |

#### get_user_account

| 測試案例 | 預期結果 |
|---------|---------|
| 有交易紀錄的使用者 | 200，回傳 balance + availableBalance |
| 無交易紀錄的使用者 | 200，balance = 0, availableBalance = 0 |
| 缺少 userId 參數 | 400 |

### 8.5 排程模組測試

#### OrderSettlementQueue

| 測試案例 | 預期結果 |
|---------|---------|
| 建單後任務進入 DelayQueue | 任務存在且 delay 時間正確 |
| Deadline 到達，任務自動彈出 | 觸發結算，狀態 OPEN → CLOSED → SETTLED |
| Deadline 到達，有人餘額不足 | 狀態 OPEN → CLOSED → FAILED |
| 刪除訂單後，任務從 DelayQueue 移除 | 不再觸發結算 |
| 應用重啟後恢復 | DB 中 status=OPEN 的訂單重新放入 DelayQueue |
| 應用重啟後，已過期的 OPEN 訂單 | 立即觸發結算 |
| 結算拋出非餘額不足的例外 | 重新入隊，間隔依序 1、2、4、8、16 秒 |
| 訂單停在 CLOSED 時再次結算 | 從扣款步驟接續，狀態 → SETTLED |
| 重試滿 5 次仍失敗 | 不再入隊，通知團主與管理員 |
| 結算正常結束 | 清除重試次數，移出 processing |
| 認領到期訂單 | 只取出截止時間已到的，一次最多 10 筆（由早到晚）；取出者移到 processing，score = 認領時間 + 60 秒 |
| 處理中的訂單 | 不會被再次認領 |
| 兩個實例同時認領 20 筆到期訂單 | 各自拿到的訂單沒有交集，合起來剛好 20 筆 |
| 例外重試 | 放回 queue 並移出 processing；次數用完時兩邊都不在 |
| 租約未到期 | 不回收 |
| 租約已到期 | 放回 queue 立即到期、移出 processing、重試次數 +1 |
| 租約逾期且重試次數已用完 | 不放回，移出 processing、清除次數，通知團主與管理員 |
| 兩個實例同時回收同一筆 | 只放回一次，重試次數只 +1 |
| 取消處理中的訂單 | 從 queue 與 processing 一併移除 |
| 認領後機器消失 | 租約到期被回收，另一台重新認領並完成結算，只扣一次款 |
| 兩個實例同時結算同一張已截止訂單 | 狀態 SETTLED，每人只扣一次、交易紀錄每人一筆，搶輸的一方不拋例外 |
| 租約已被別的實例重新認領後才確認 | 不動接手者的 processing 紀錄與重試次數 |
| 租約已被別的實例重新認領後才重試 | 不放回 queue、不計次、不動接手者的紀錄 |
| 結算成功但確認失敗 | 不重試、不計次，同批其餘訂單照常處理 |
| 重試次數用完 | 放進待通知集合；通知失敗放回，下一輪再送 |
| 待通知的訂單已是 SETTLED／FAILED／CANCELLED | 不發放棄通知 |

### 8.6 WebSocket 測試

| 測試案例 | 預期結果 |
|---------|---------|
| 用戶下單後收到餘額變動信號 | `/user/queue/balance` 收到 BALANCE_CHANGED |
| 用戶刪除品項後收到餘額變動信號 | `/user/queue/balance` 收到 BALANCE_CHANGED |
| 扣款成功後參與者收到餘額變動信號 | 每位參與者各收到一次 BALANCE_CHANGED，未參與的團主不收 |
| 扣款成功後通知 | `/user/queue/notification` 收到 SETTLEMENT (result=SETTLED) |
| 扣款失敗後通知 | `/user/queue/notification` 收到 SETTLEMENT (result=FAILED) |
| 自動重試用完後通知 | 團主與管理員的 `/user/queue/notification` 收到 SETTLEMENT (result=ERROR) |
| 其他用戶下單不會收到通知 | 非當事人不收到 BALANCE_CHANGED |
| 未認證的 WebSocket 連線 | 拒絕連線 |

### 8.7 Mapper 整合測試重點

| Mapper | 重點驗證 |
|--------|---------|
| OrderMapper | `getOrderDetail` 的 JOIN 查詢回傳結構正確 |
| OrderMapper | `getUserAvailableBalance` 計算邏輯：users.balance - OPEN、CLOSED 及 FAILED 訂單金額 |
| OrderMapper | `insertOrderItems` 寫入後 subtotal (generated column) 自動計算 |
| OrderMapper | `selectByStatus` 查詢指定狀態的訂單 (重啟恢復用) |
| UserMapper | `casDebit` CAS 扣款：UPDATE balance WHERE balance >= amount |
| TransactionMapper | 批次 insert 多筆 transaction 紀錄 |

### 8.8 儲值模組測試

#### 入帳與查單(RechargeIntegrationTest、RechargeServiceTest)

| 測試案例 | 預期結果 |
|---------|---------|
| 入帳 | 儲值單 SUCCESS + paid_at、餘額增加、一筆 RECHARGE 流水(recharge_id、closing_balance) |
| 同一筆入帳兩次 / 兩個執行緒同時入帳 | 餘額只加一次、流水只有一筆 |
| 寫流水失敗 | 儲值單狀態與餘額一起回滾 |
| 過期關單與入帳同時處理同一筆 | 只會是 SUCCESS(加一次)或 CLOSED(沒加)其中之一 |
| 入帳 commit 後 | 推播入帳後的可用餘額 |
| 回呼遺失、已付款 | 下一次主動查單入帳 |
| 建立超過 10 分鐘的單 | 不在主動查單範圍 |
| 通道回覆未付款 / 查無此單 | 維持 WAITING,之後付款仍可入帳 |
| 主動查單其中一筆失敗 | 其他筆照常入帳 |
| 過期:已付 / 未付 / 查單失敗 | SUCCESS / CLOSED / 維持 WAITING |
| 通道回覆 PAID 但金額不符 | 不入帳 |

#### 儲值端點(RechargeControllerTest)

| 測試案例 | 預期結果 |
|---------|---------|
| 建立儲值單 amount=500 | 200,WAITING,餘額與流水不變 |
| amount = 0 / -1 / 50001 / 1.5 / null | 400,不建立儲值單 |
| body 帶別人的 userId | 儲值單仍屬於呼叫者 |
| 通道建立付款失敗 | 502,不留下 WAITING 的單 |
| 查別人的儲值單 / 查無此單 | 404 |
| 模擬付款 ONCE / TWICE | SUCCESS,餘額只加一次 |
| 模擬付款 DROP | WAITING,主動查單後 SUCCESS |
| 偽造回呼(沒付款就送) | 200,不入帳 |
| 回呼時查通道失敗 | 5xx,狀態不變 |
| 通道付款期限已過再付款 | 400 |

#### 會計對帳端點(AdminQueryControllerTest)

| 測試案例 | 預期結果 |
|---------|---------|
| 不帶篩選查全部交易紀錄 | 200,全體使用者分頁 |
| 依 type + userId 篩選 | 儲值為正帶 rechargeId,扣款為負帶 orderId |
| 依日期區間篩選 | 起訖日都包含,由新到舊 |
| 依狀態查儲值單 | 只回該狀態 |
| 人工對單:CLOSED 但通道已付款 | SUCCESS,流水 createdBy = 會計 |
| 人工對單:未付款 / 已入帳 / 查無此單 | 狀態不變 / 不變 / 404 |
| 沒有角色或只有客服 | 三個端點都 403,對單不異動資料 |

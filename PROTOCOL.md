# ChaiCMD 通訊協定（App ↔ PC Agent）

版本：1.0.0。本文件是手機端 App 與 PC 端 agent 的對接依據，兩端都以此為準。

## 傳輸層

- 原生 WebSocket：`ws://<host>:<port>/`，預設 port **8765**（App 連線頁可改）。
- 每則訊息是一個 JSON 文字框，UTF-8 編碼。每則訊息必有 `type` 欄位。
- 通道只應存在於私人網路（例如 Tailscale 區網），不要暴露在公開網際網路。

## 驗證（所有連線都要，密碼由 PC 端管理）

1. 連線建立後，agent 先送 `{"type":"auth_required"}`。
2. App 跳出密碼框，使用者輸入 PIN 或密碼，App 送 `{"type":"auth","password":"..."}`。
3. 密碼由 agent 端保存與驗證。**App 不儲存密碼**（不進 UserDefaults、Keychain 或任何檔案），只存在於輸入框與該次傳送。
4. 驗證成功 agent 回 `{"type":"auth_ok"}`，可帶 `agent` 物件（名稱、版本、主機名等任意鍵值，App 會顯示在連線頁）。
5. 驗證失敗 agent 回 `{"type":"auth_failed","message":"..."}`，連線保持開啟，App 顯示錯誤並讓使用者重試。
6. 驗證完成前，agent 對 `auth` 以外的任何訊息一律回 `error` 拒絕。
7. 每次新連線（包含斷線重連）都要重新走一次驗證，沒有例外。

## 訊息總表

App → Agent：

| type | 欄位 | 說明 |
| --- | --- | --- |
| `auth` | `password`: string | 回應 `auth_required`，送出密碼。 |
| `list` | — | 請求目前所有工作階段清單。 |
| `create` | `shell`: string, `cols`: int, `rows`: int | 建立新工作階段。`cols`/`rows` 是初始大小（App 量不到實際尺寸時用 80×24），建立後 App 會再送 `resize` 修正。 |
| `attach` | `sessionId`: string | 連接（或重連）到既有工作階段，接收重送＋即時輸出，見下節。 |
| `input` | `sessionId`: string, `data`: string | 使用者輸入（UTF-8 字串；按鍵與 ESC 序列皆為 ASCII/UTF-8）。 |
| `resize` | `sessionId`: string, `cols`: int, `rows`: int | 終端機尺寸變化。 |
| `close` | `sessionId`: string | 結束該工作階段（連同其程式）。 |

Agent → App：

| type | 欄位 | 說明 |
| --- | --- | --- |
| `auth_required` | — | 連線後的第一則訊息，要求驗證。 |
| `auth_ok` | `agent`: object（可選） | 驗證成功；`agent` 內容顯示於連線頁。 |
| `auth_failed` | `message`: string（可選） | 驗證失敗，可重試。 |
| `sessions` | `sessions`: [Session] | 回應 `list` 的完整清單（執行中與已結束都含）。 |
| `created` | `session`: Session | 回應 `create`；建立者視為已 attach，不需再送 `attach`。 |
| `output` | `sessionId`: string, `data`: string | 工作階段輸出（UTF-8 字串，可含 ANSI 序列）。重送與即時輸出都用這一則，App 依到達順序直接渲染。 |
| `closed` | `sessionId`: string | 工作階段已結束（程式結束或被 `close`）。 |
| `error` | `message`: string, `sessionId`: string（可選） | 通用錯誤。 |

## Session 物件

```json
{
  "id": "不重複的字串，由 agent 產生",
  "shell": "cmd",
  "createdAt": "2026-12-22T00:30:00.000Z",
  "status": "running"
}
```

- `shell` 只能是四個值：`cmd`、`powershell`、`cmd_admin`、`powershell_admin`。
- `createdAt` 為 ISO 8601（UTC）。
- `status` 只能是 `running` 或 `closed`。

## 工作階段存續與輸出重送（Scrollback Replay）

這是本協定的核心行為，agent 必須照做：

- **工作階段活在 agent／PC 端**，與 App 程序和 WebSocket 連線完全獨立。App 被使用者從多工畫面滑掉（force quit）、手機重開機、連線中斷，都**不影響**工作階段與其中正在跑的程式。
- 工作階段只在三種情況消失：使用者明確 `close`、程式自己結束、agent 或 PC 重啟。
- **輸出緩衝**：agent 必須為每個工作階段保留一份輸出緩衝（ring buffer），不論當下有沒有人 attach，程式的輸出都要持續寫入緩衝。緩衝大小建議至少保留**最近 2 MB**，且應做成可設定。
- **Attach 流程**：收到 `attach` 後，agent 先依原始順序把緩衝內容以一至多則 `output` 重送（replay），重送完畢後接著送即時輸出。同一個連線內對同一工作階段重複 `attach` 不應重送第二次（App 端也會避免重複送出）。
- **App 端對應行為**：App 直接把重送與即時輸出接續 feed 進終端機渲染，看不出斷點。若該視窗在上一個連線已顯示過舊內容，App 會在送出 `attach` 前先清空畫面，讓重送的緩衝完整取代舊畫面、不會重複。
- 因此使用者 force quit App 後重新打開、重新連線驗證，在「歷史」會看到還在跑的工作階段，點進去（attach）就能看到包含離線期間新輸出的完整最新進度，接著繼續即時串流。

### 緩衝上限的誠實限制

- 緩衝是有限的。輸出量超過上限後，**最早的輸出會被擠掉**（ring buffer 覆寫），重送只能保證最近約 N MB 的內容，不是逐字完整的歷史。
- 長時間大量輸出的程式（例如連續跑幾小時的建置或訓練日誌），attach 後看到的是最近的部分；更早的部分無法復原。
- 若某次重送的開頭不是該工作階段的真正開頭（曾被擠掉），agent **建議**在重送最前面補送一則提示輸出，例如：`"\r\n[更早的輸出已超出緩衝上限，未保留]\r\n"`，讓使用者知道內容有缺口。

## 其他約定

- 同一連線可以同時 attach 多個工作階段；`output` 以 `sessionId` 區分。
- `input`、`resize` 只對已 attach 的工作階段有意義；未 attach 就送，agent 回 `error`。
- 未知 `type`：接收方忽略，不要斷線。
- agent 送出的 JSON 若含本文件未定義的額外欄位，App 會忽略，方便日後擴充。

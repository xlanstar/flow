# Player API

> 播放器唯一的公開介面 `PlayerAPI`，以及經由它的平台整合。總覽見 [`architecture.md`](../architecture.md)。

## Command／Property 系統

整個播放器的「公開介面」，UI、自動化與模組使用同一套（借鏡 mpv），確保模組能做到內建 UI 能做的任何事。`PlayerAPI` 定義於 `FlowPlayerAPI`，由 `FlowController` 的 `PlayerController` 實作；`FlowEngine` 經 `PlayerBackend`（`PlayerAPI` 加上 `publish`、`register`、`unregister`、`emit` 與統計、縮圖的 provider）註冊 Command handler、寫入唯讀 Property 並觀察 Property，不依賴 `PlayerController`。

```swift
@MainActor
public protocol PlayerAPI: AnyObject {
    var properties: [PropertyDescriptor] { get }    // 目錄，可觀察
    func value<Value>(of key: PropertyKey<Value>) -> Value
    /// 未登記、唯讀與無效值拋錯；正規化後（如 clamp）的值才存入
    func set<Value>(_ key: PropertyKey<Value>, to value: Value) throws(PropertyError)
    func observe<Value>(_ key: PropertyKey<Value>, _ handler: @escaping @MainActor (Value) -> Void) -> ObserverToken
    func value(ofProperty name: String) -> PropertyValue?
    /// 依名稱觀察（如模組節點讀的 Property）；未登記時為 nil
    func observe(property name: String, _ handler: @escaping @MainActor (PropertyValue?) -> Void) -> ObserverToken
    func set(property name: String, to value: PropertyValue) throws(PropertyError)
    func execute<Arguments>(_ command: CommandKey<Arguments>, _ arguments: Arguments) async throws
    var commands: [CommandDescriptor] { get }            // 有文字形式的 Command，可觀察
    func execute(_ command: InputCommand) async throws   // 文字形式，見按鍵綁定
    func execute(line: String) async throws              // 一行指令，解析後同上（extension）
    var bindings: [InputBinding] { get }                 // 按鍵綁定
    func onEvent(_ handler: @escaping @MainActor (PlayerEvent) -> Void) -> ObserverToken
    var statistics: PlayerStatistics { get }             // 統計，每次讀取時拉取
    func thumbnail(at time: MediaTime, maxSize: PixelSize) async throws -> VideoThumbnail?   // 縮圖
}
```

- **Property**：具名、型別化、可觀察；`value(of:)` 參與 Observation tracking，SwiftUI 直接更新。清單與行為見 [`properties.md`](../properties.md)。
    - **目錄**：每個 Property 以 `PropertyDescriptor` 登記名稱、值型別、預設值、唯讀、可否保存、`cycle` 的步階（`steps`）、正規化與給自動化的說明；內建目錄為 `FlowController` 的 `BuiltinProperties.swift`（名稱的 `PropertyKey` 在 `FlowPlayerAPI` 的 `PlayerVocabulary.swift`），只收核心會讀寫的 Property，預設值、步階與正規化屬播放器的規則，不在契約；`PropertyKey` 只是型別化的名稱，規則一律取自登記的描述，不取自呼叫端。
    - **擁有者**：內建以外的 Property、Command 與預設按鍵綁定，由擁有者經 `VocabularyRegistry` 在執行期登記，撤銷擁有者即一併移除；`properties`、`commands`、`bindings` 皆可觀察。`PlayerController.makeRegistrar(owner:)` 建立 `VocabularyRegistrar`，依建立順序排列各擁有者的按鍵綁定：
        - 前端：核心不讀的（`window.fullscreen`、`window.keep-aspect`、`window.statistics`、`mcp.*`）由前端以 `FrontendVocabulary` 提供，`PlayerController` 建立時以 `frontend` 擁有者登記（App 以 `FlowPlayer(vocabulary: .flowUI)`）。handler 需要 App 的 Command 由 App 經 `FlowPlayer.makeVocabulary(owner:)` 登記：`playlist-prev`、`playlist-next`（同 mpv）開啟 `playback.path` 同資料夾中、依檔名排序（`localizedStandardCompare`，同 Finder）的上一個／下一個影音檔（`UTType.audiovisualContent`，略過隱藏檔），經 App 的開檔路徑依播放紀錄續播；`FlowUI` 以 `VocabularyRegistry.registerFolderPlaylist(player:open:)` 提供，按鍵綁定在 `FrontendVocabulary.flowUI`。
        - 模組：經 `ModuleContext.vocabulary` 登記，模組停用時撤銷（見 [Module API](modules.md#module-api)）。
        - 名稱重複拋 `RegistrationError.duplicate`，撤銷後登記拋 `.revoked`。可保存的 Property 晚於設定檔登記時，以設定檔與單檔覆寫中的值起始。
    - **未登記**：型別化讀取回傳值型別的 `placeholder`（`false`、`0`、空值、`nil` 或第一個選項），不 trap；觀察可早於登記、跨越撤銷，登記時改為預設值、撤銷時回到 `placeholder` 並清除各層的值。名稱相同但值型別不同時視同未登記。
    - **選項**：`PropertyType.choice` 的值為固定選項之一的字串，Swift 以 `PropertyChoice`（raw value 為 `String` 的 `CaseIterable`）表示，如 `playback.state`。
    - **物件**：`PropertyType.object` 的值為 `PropertyObject`（鍵有序），`settings.json` 與 MCP 以 JSON 物件讀寫（MCP 寫入的鍵依字母排序）；`settings.json` 中物件的陣列一行一個。正規化可只以預設值取代無效的部分（`PropertyDescriptor.invalidParts`），其餘照常套用，設定問題列出這些部分。
    - **依名稱存取**：`value(ofProperty:)`、`set(property:to:)` 以 `PropertyValue` 讀寫，解碼後與型別化 API 走同一套規則；供 MCP 等只有名稱的呼叫端，MCP 的 `set` schema 與 `status` 由目錄產生。
    - **唯讀**：只有引擎經 `PlayerController.publish`、擁有者經 `VocabularyRegistry.publish`（限自己登記的）寫入；前端與模組只拿到 `PlayerAPI`，碰不到 Kernel。
    - **分層**：有效值取最高的已設定層，`內建預設 < 使用者設定 < 單檔覆寫 < 執行期`；使用者設定即 `settings.json`（見[設定](#設定)）。`set`、`publish` 寫入執行期層；`PlayerController.replaceUserSettings(_:)`、`replaceFileOverrides(_:)` 整批替換使用者設定與單檔覆寫層，只收可保存（`PropertyDescriptor.isSavable`）的 Property，其餘以 `PropertyError` 回報。使用者設定改變的 Property 一併清除執行期的值，改過的設定立即生效；`replaceFileOverrides(_:)` 清除其中每個 Property 的執行期值，剛開啟的檔案記住的值優先於前一個檔案留下的調整，其餘調整照常保留到下一個檔案。

- **Command**：具名、參數型別化、可非同步：`load`（`LoadRequest`：URL、`paused` 與 `start`）、`seek`（`SeekRequest`：絕對或相對目標與 `SeekMode`；相對目標以進行中 seek 的目標為基準，見[狀態機與 Seek](engine.md#狀態機與-seek)）、`play`、`pause`、`stop`、`frame-step`（`FrameStepRequest`：幀數；暫停並顯示下一幀或上一幀，見[逐幀](engine.md#逐幀)）、`set`、`add`、`cycle`。
    - **`set`、`add`、`cycle`**：泛用的 Property 操作（同 mpv），由 `PlayerController` 處理、不需引擎。`set`（`SetRequest`：名稱與文字）依描述的型別解碼文字後同 `set(property:to:)`：Bool 為 `yes`、`no`（或 `true`、`false`），數字，字串與選項原樣，可選值以 `no`（或 `null`）設為 `nil`（如以 `sub.track` 關閉字幕）；陣列與物件（如 `render.frame-nodes`）沒有文字形式，拋 `PropertyError.notText`。`add`（`AddRequest`）對整數或小數 Property 加減；`cycle`（`CycleRequest`：`up` 或 `down`）切換 Bool，或依描述移到下一個值：選軌（`selectedTrackKind`，如 `sub.track`）在關閉與 `playback.tracks` 中該類的各軌間、`choices`（`PropertyChoice` 的各值，或字串的固定值接上 `choicesProperty` 的 id，如 `render.scale`）、`steps`（如 `playback.rate`）；到端點繞回，`steps` 則停住，除非 `wrapsSteps`（如 `video.rotate`）。結果與 `set` 走同一套正規化（如 clamp）。
- **`load`**：UI、MCP 與模組呼叫時行為相同。
    - 已開啟媒體時，先開啟新的來源與容器（`MediaSourceFactory`、demuxer）；開不了時拋 `PlayerError`，目前的媒體繼續播放，Property 不變也不發 Event。
    - 開啟後才卸載目前的媒體，再把 `LoadRequest.paused`（預設 `false`）寫入 `playback.paused` 並進入 `loading`：新檔案一定播放，除非要求暫停；載入期間設為暫停則停在首幀。
    - 未開啟媒體時直接進入 `loading`；此後的失敗（含開不了、沒有可播放的軌）進入 `error`。
    - `LoadRequest.start`（同 mpv `start`）：資料平面執行緒開始前即以 exact seek 移到該位置（限制在媒體內），第一個顯示的幀就是該處的幀；`fileLoaded` 時 `playback.position` 已是該位置，不發出 `seek` Event。
- **縮圖**：`thumbnail(at:maxSize:)` 回傳進度列的預覽，由引擎另開的縮圖 pipeline 產生（見[縮圖](engine.md#縮圖)）；`PlayerController.provideThumbnails` 由 `PlayerSession` 登記。
- **Event**：`fileLoaded`、`seek`、`playbackRestart`（load 或 seek 後首幀顯示；往前 `frame-step` 不 seek，兩者都不發出，見[逐幀](engine.md#逐幀)）、`trackSwitched`（播放中改 `sub.track` 生效，見[軌道選擇](subtitles.md#軌道選擇)）、`endFile`（EOF、停止或錯誤）。
- **順序**：Property 先更新，再發出 Event；handler 收到 Event 時相關 Property 已是新值（如 `fileLoaded` 時的 `playback.state`、`playback.duration`）。`playback.error` 在 `playback.state` 變為 `error` 之前寫入。Property 的 observer 在寫入時同步呼叫，因此也早於 Event。

### 按鍵綁定

按鍵綁定是資料而非 UI 程式碼：每行一個按鍵與一行指令，格式同 mpv 的 `input.conf`（如 `SPACE cycle playback.paused`、`RIGHT seek 5`）。

- **預設表**：`FlowController` 的 `InputConf.defaults`，`PlayerController` 建立時以 `InputBinding.list(parsing:)`（`FlowController`）解析，再依擁有者的建立順序接上各擁有者以 `VocabularyRegistry.bind` 登記的綁定（前端的 `FrontendVocabulary.bindings`、模組的），擁有者撤銷時移除；各鍵見 [`getting-started.md`](../getting-started.md#快捷鍵)。同一個鍵後出現的綁定在原位取代前面的（前端的綁定與 `input.conf` 皆同），新的鍵接在最後，`KEY ignore` 移除該鍵，引號外以 `#` 開頭的字起為註解。
- **使用者的 `input.conf`**：`~/.config/flow/input.conf`（見 [`settings.md`](../settings.md#inputconf)），由 `FlowSettings` 的 `SettingsFile` 與 `settings.json` 一起讀取與監看，以 `PlayerController.replaceUserBindings(_:)` 疊在預設表上（`InputBinding.list(parsing:over:)`）；無法解析的行列為 `SettingsIssue.invalidBindings`，其餘照常套用。設定視窗的「快捷鍵」頁面讀寫同一份檔案（見[設定](#設定)）。
- **`PlayerAPI.bindings`**：合併後的綁定，可觀察；選單、快捷鍵與控制列的提示（如「Play (Space)」）都由它產生，改檔後立即更新。
- **按鍵**（`KeyChord`）：平台中立的名稱，修飾鍵 `Ctrl+`、`Alt+`、`Shift+`、`Meta+`（macOS 的 ⌘）在前；特殊鍵 `SPACE`、`ENTER`、`ESC`、`TAB`、`BS`、`DEL`、`LEFT`、`RIGHT`、`UP`、`DOWN`、`HOME`、`END`、`PGUP`、`PGDWN`，名稱與修飾鍵不分大小寫；其他為單一字元，分大小寫（`M` 即 Shift+M）。
- **指令**（`InputCommand`）：名稱與以空白分隔的參數，由 `PlayerAPI.execute(_:)` 依 `PlayerAPI.commands` 中的 `CommandDescriptor` 解析成型別化參數再執行；名稱不明拋 `CommandError.unknownCommand`，參數不合拋 `invalidArguments`。按鍵綁定、`flow -c`（`execute(line:)`）與 MCP 的 Command tool 都經 `execute(_:)` 執行，失敗以 `failureMessage(for:)` 寫成同一句英文。`commands` 為內建的 `CommandDescriptor.builtins`，再接上擁有者以 `VocabularyRegistry.register(_:arguments:summary:parse:handler:)`（無參數的 Command 用 `register(_:summary:handler:)`）登記的：`CommandKey` 讓 `parse` 的結果與 handler 的參數同型別，registrar 以參數語法與說明建立 `CommandDescriptor`。`CommandDescriptor` 另有用法（`usage`：名稱接參數語法，如 `seek <seconds> [relative|absolute] [exact|keyframe]`）與一句英文說明（`summary`），MCP `command` tool 的說明與快捷鍵編輯器的參數錯誤提示由它們產生。內建有文字形式的 Command：
    - `seek <秒> [relative|absolute] [exact|keyframe]`：預設 `relative`、`exact`。
    - `set <property> <值>`：值的寫法見 [Command](#commandproperty-系統) 的 `set`。
    - `add <property> [<數值>]`：預設 1。
    - `cycle <property> [up|down]`：預設 `up`。
    - `frame-step [<幀數>]`：1（預設）或 −1，−1 為上一幀。
    - `play`、`pause`、`stop`。
- **引號**（同 mpv）：含空白或以 `#` 開頭的字加雙引號（`"a b"`，可用 `\"`、`\\`、`\n`、`\r`、`\t` 跳脫）或單引號（`'…'`，原樣），閉合的引號後須接空白或行尾；引號外的 `\` 與字中的引號照字面。`InputCommand.words(in:)` 拆字（`InputConfDocument` 也用它），引號未閉合或跳脫不明時整行無法解析（`execute(line:)` 拋 `invalidArguments`）；`description` 只為需要的字加雙引號，寫回 `input.conf` 與錯誤訊息都能讀回。按鍵不加引號，照原樣讀到空白為止（如 `"` 鍵）。
- **前端**：只負責把綁定轉成平台的快捷鍵與選單項目，動作一律執行綁定的指令，不另寫行為。

### 設定

`FlowSettings` 的 `SettingsFile` 讀取 `~/.config/flow/settings.json`（格式見 [`settings.md`](../settings.md#settingsjson)），經 `SettingsSink`（`PlayerController` 實作，只能替換使用者設定層與按鍵綁定）以 `replaceUserSettings(_:)` 整批寫入使用者設定層；同資料夾的 `input.conf` 見[按鍵綁定](#按鍵綁定)；前端經 `FlowSettingsAPI`（前端專用，模組看不到）的 `UserSettings` 讀取檔案位置與問題，`FlowPlayer` 在啟用模組前讀取並開始監看（見[啟用與停用](modules.md#啟用與停用)），App 由 `FlowPlayer.settings` 取得；Benchmarks 經 `@_spi(Benchmark)` 的 `init` 建立，不讀使用者設定。

- **讀取**：啟動時在 main actor 同步讀取，第一個檔案即以設定播放；之後由 `FileWatcher` 以 `DispatchSource` 監看資料夾（改名、新增、刪除）與檔案本身（就地寫入），事件停止 50 ms 後在背景 queue 讀檔，再回 main actor 套用；內容不變時不做事，讀檔後 `SettingsFile` 又寫過檔時捨棄並重讀，舊內容不蓋過剛寫入的值。檔案 I/O 只在這裡，不進資料平面。
- **解析**：`JSONCDocument` 解析允許註解與結尾逗號的 JSON，保留每個頂層成員的位置。
- **寫入**：`UserSettings.set(setting:to:)` 以描述正規化後，重新讀檔、以 `JSONCDocument` 定位再寫回：有該鍵（重複時取最後一個）就只換掉值，沒有就接在最後一個成員之後（同一行的註解之後，沿用其縮排），沒有物件就建立；其餘文字不動。連結先解析到它指向的檔案再原子寫入，連結不被取代。寫入後立即套用，之後監看讀到同樣的內容不做事。檔案有語法錯誤或無法讀取時拋 `SettingsError.fileHasErrors`，不寫入。
- **寫入清單**：`UserSettings.update(list:_:)` 供 `render.frame-nodes`、`render.display-nodes`：重新讀檔後把檔案目前的項目（原文的值，未正規化）交給呼叫端，回傳保留（`.kept`，可附變更的成員）與新增的項目，`nil` 表示不改、只套用讀到的內容。保留的項目沿用原文，只換掉變更的成員，註解隨其下或同一行的項目移動，移除的項目留下其註解；檔案中的清單無效時拋 `.invalidValue`，不寫入。
- **寫入 `input.conf`**：`UserSettings.bind(_:to:)` 同樣重新讀檔，以 `InputConfDocument`（`FlowController`，`InputBinding.list(parsing:over:)` 也以它解析）定位各行的按鍵與指令：該鍵有綁定的行（多行時取最後一行，即生效的那行）只換掉指令，按鍵的寫法、空白與註解不動，沒有就在檔尾加一行；`KEY ignore` 亦同。`resetBinding(_:)` 刪除該鍵的所有行，回到預設綁定。無法解析的行保留；指令的字依需要加引號，寫回後仍不能讀回同一個綁定的（如按鍵 `#`）拋 `.invalidBinding`。連結與套用同 `settings.json`；檔案無法讀取時拋 `.fileHasErrors`。
- **預設綁定**：`UserSettings.defaultBindings` 為 `input.conf` 疊上之前的綁定（內建、前端與模組的，可觀察），與 `PlayerAPI.bindings` 比對即知哪些鍵被 `input.conf` 取代、新增或移除。
- **讀取值**：`UserSettings.value(ofSetting:)` 為檔案給的正規化值（可觀察），`properties` 為可保存的 Property。
- **問題**：`UserSettings.issues`（`SettingsIssue`，可觀察）依檔案順序列出語法錯誤（行、欄與英文 detail）、讀取失敗（含不是有效的 UTF-8，此時也不寫入該檔）、不明的鍵、不能保存的 Property、無效的值與 `input.conf` 無法解析的行；`message` 依 App 的語言。語法錯誤與讀取失敗時保留先前的設定，其餘只略過該鍵。App 在問題改變時以提示顯示。

### 錯誤

載入與播放失敗以 `PlayerError` 表達：穩定的 `code`（如 `cannotOpen`、`unsupportedFormat`、`decodeFailed`）加上英文的 `detail`（失敗的元件與原因，供 log 與回報）。`PlayerError` 是 `LocalizedError`，`localizedDescription` 為依 `code` 給使用者的訊息（`PlayerError.Code.message`，依 App 的語言，見[本地化](#本地化)）；`detail` 不翻譯。

- **原因**：`failureReason` 為系統以 App 的語言寫的原因，有才填：來源 `connect` 或讀取時拋出的 `LocalizedError` 的 `errorDescription`（如網路來源的 `URLError`、HTTP 狀態），`FlowFFmpeg` 讀取失敗時轉交來源的（含 HLS segment 的）；英文的 `detail` 不算。demuxer 因帶原因的來源錯誤而開不了媒體時，載入以 `cannotOpen` 失敗，而非 `unsupportedFormat`。`FlowUI` 的錯誤提示在訊息之後另起一行顯示它（`PlayerModel.alertMessage(for:)`）。

- Command 失敗時拋 `PlayerError`；被較新的 `load` 或 `stop` 取代的 `load` 拋 `CancellationError`。`play`、`pause`、`seek`、`frame-step`、`playlist-prev`、`playlist-next` 在未開啟媒體時拋 `notLoaded`；`seek` 與往回的 `frame-step` 在無法 seek 的媒體（`playback.seekable` 為 `false`）拋 `notSeekable`，播放繼續；`frame-step` 在 seek 進行中、`ended` 時往前，或沒有影像時（同 mpv，純音訊不逐幀）只暫停，不拋錯（見[逐幀](engine.md#逐幀)）。
- `FlowPlayer.attach(_:)` 找不到能顯示 view 的 presenter 與 display runtime 時拋 `displayFailed`，`shutdown()` 後拋 `shutDown`。
- 播放失敗時依序寫入 `playback.error`、`playback.state`（`error`），再發出 `endFile(.error)`；下次 `load` 或 `stop` 清除。

### 統計

`PlayerAPI.statistics` 回傳 `PlayerStatistics`（`FlowPlayerAPI`），前端、模組、MCP 與 Benchmarks 都讀這一份；累計值只增不減，兩次讀取相減即區間值。

- **讀取端**：統計 OSD（見[可觀測性](../architecture.md#可觀測性)）、設定視窗「處理」頁面的列與流程（見[設定視窗](../settings.md#設定視窗)）、MCP `statistics`、Benchmarks。
- **按需拉取**：每次讀取時 `PlayerController` 呼叫 `PlayerSession` 登記的 provider，讀出原子計數器；沒人讀時不做任何事。不做成 Property 或 Event：計數每幀都變，發布須每幀或定時在 main actor 寫入與通知觀察者，即使沒人看也要付；讀取端（OSD、MCP）自己決定頻率。
- **`playback`**：核心的 `PlaybackStatistics`：顯示、丟棄、隱藏、溢出、延遲幀、underrun 與呈現延遲。隱藏幀見[閒置與停頓](rendering.md#閒置與停頓)，延遲幀的定義見[選幀](engine.md#時鐘與-av-同步)。
- **`sync`**：實際的同步模式（`mode`：顯示器推進時鐘時才是 `display-resample`，否則為 `audio`，不論 `video.sync`）、量測的影片速度與音訊的重取樣比（`videoSpeed`、`audioSpeed`，`audio` 時為 1）、每幀的刷新數（`vsyncsPerFrame`，如 5、2.5；`audio` 時為 `nil`）與刷新格線從時鐘重建的次數（`slips`），見[同步模式](engine.md#時鐘與-av-同步)。
- **`display`**：與 presenter 配對的 runtime 經 `DisplayConnection.statistics` 回報的 `DisplayCounters`：提交、略過、pass 數、GPU 時間、解碼 surface 與 zero-copy 不符的幀數（見 [Runtime 介面](rendering.md#runtime-介面)）；attach 前為 `nil`，重新配對時從 0 開始。GPU 時間與錯誤只含 runtime 量到的幀（`gpuFrames`），不同於提交數：每 2 秒內至少讀一次的讀取端得到逐幀的 GPU 時間，否則為抽樣（見 [DisplayRuntime](rendering.md#displayruntime) 的計時）。
- **`planPassCount`**：目前 `DisplayPlan` 的 pass 數，須等於 `display.lastPassCount`（見 [Pass 數](../benchmark.md#pass-數)）；`planRedrawPassCount` 為同一幀只有 overlay 改變時重做的 pass 數（`DisplayPlan.redrawPasses`，沒有時為 0），這種幀計入 `display.framesRedrawn`，其 `lastPassCount` 等於它。
- **`components`**：目前媒體選用的實作（`ActiveComponents`），含字幕軌的解碼器與 renderer（字幕關閉時為 `nil`，切換後跟著更新）；未開啟媒體時皆為 `nil`。
- **`video`**：目前影片的格式協商結果，沒有影像時為 `nil`：
    - `source`：demuxer 回報的 `VideoFormat`（來源色度與位元深度、標示的色彩、HDR metadata）。
    - `pixelFormat`、`isNativeLayout`：解碼器的輸出排列（`VideoPixelFormat` 名稱），以及是否為原生排列（`VideoDecoder.outputIsNative`，見[解碼策略](engine.md#解碼策略)）；換用解碼器時跟著更新。
    - `output`：目前 `DisplayPlan` 的 drawable 尺寸、格式（`DisplayPixelFormat` 名稱）、`OutputColor` 與補齊未指定欄位後的來源色彩；Display Graph 編譯前為 `nil`。
- **`frameSegments`、`prereadFrames`、`nodes`**：Frame Graph 的各段（含輸出幀率）、在 `FrameQueue` 等待顯示的幀數，與節點：先是 `render.frame-nodes` 各項的節點、所在段或略過原因（見 [Frame Graph](rendering.md#frame-graph) 的統計），再是提供給目前 Display Graph plan 的節點、hook、所在 pass 或略過原因（`NodePosition.display`，見 [Hook Points](rendering.md#hook-points)），最後是 `render.display-nodes` 中沒有節點的項目（`hook` 為 `nil`）；實例的節點另有 `entry` 與 `type`（見[節點類型與參數](rendering.md#節點類型與參數)），及其 pass 的 GPU 時間（`gpuFrames`、`gpuTime`，runtime 依 `DisplayConnection.passTimes(for:)` 回報，換 plan 時從 0 開始；sampler 的 pass 含內建步驟，`sharesPass` 為 true）與逾時 bypass 的原因（`bypassReason`，見[編譯](rendering.md#編譯)）；沒有 Frame Graph 時前兩者為空與 0，`nodes` 仍列出略過的項目；沒有影像時 `nodes` 只有沒有節點的 Display 項目（如編譯失敗的使用者 shader），供設定視窗列出原因。各段的計數不跨檔案，`render.frame-nodes` 改變時從 0 開始。Display 節點的 GPU 時間同 `display` 為抽樣：讀取端每 2 秒內至少讀一次時逐幀量測。
- **契約型別**：`FlowPlayerAPI` 不依賴 `FlowModuleAPI`，故排列以名稱表達；`ActiveComponents` 在 `FlowPlayerAPI`、`OutputColor` 在 `FlowMedia`、`DisplayCounters` 在 `FlowDiagnostics`（runtime 不需依賴 `FlowPlayerAPI`）。

## 平台整合

| 對象 | 實作 |
| --- | --- |
| SwiftUI | `FlowUI` 的 `PlayerModel` 投影 Property（是否開啟媒體看 `playback.path`），把 UI 操作轉成 Command 與 Property；錯誤顯示 `PlayerError` 的 `localizedDescription` 與 `failureReason`（見[錯誤](#錯誤)）；seek bar 拖動時 `.keyframe`、放開時一次 `.exact`；懸停時以 `onContinuousHover` 換算時間，在上方顯示時間與縮圖（`window.thumbnails`），縮圖以 `CALayer.contents` 顯示 IOSurface；`Subtitles` 選單開頭的字幕軌選擇列出關閉與 `playback.tracks` 的字幕軌、勾選 `sub.track`，軌名為語言名稱與標題（皆無時為「Track N」，同名時附序號），沒有影像或字幕軌時停用（控制列不另設字幕按鈕）；控制列最後的按鈕開關控制面板（自畫面右側滑入，疊在影片與控制列上，不縮小影片、不移動控制列；開啟時控制列不隱藏），直接寫入 `video.rotate`（0°、90°、180°、270° 四個按鈕）、色彩調整、`render.scale`（選項為自動、雙線性與 `render.scalers`）、`render.scale-light`、`render.sharpen`（已登記時才顯示）與 `sub.*` 並顯示數值；不同於 Property 預設值的控制項旁顯示重設鈕 |
| 快捷鍵 | `FlowUI` 的 `PlayerCommands` 把 `PlayerAPI.bindings` 轉成 `KeyboardShortcut` 與選單項目，執行綁定的指令（見[按鍵綁定](#按鍵綁定)）；控制列的提示列出改變同一個 Property 的綁定按鍵，沒有綁定時只顯示名稱：只改 `window.*` 的列在 `View` 選單、隨時可用，改 `video.*` 的列在 `Video` 選單，改 `sub.*` 的列在 `Subtitles` 選單的字幕軌選擇之後，其餘列在 `Playback` 選單，這三者都在開啟媒體後才可用，相鄰項目的 Property 類別或 Command 不同時以分隔線隔開 |
| 設定視窗 | `FlowUI` 的 `SettingsView` 版面同系統設定：`NavigationSplitView` 的側欄切換頁面（「一般」「介面」「影像」「音訊」「字幕」「快捷鍵」「MCP」「模組」與模組的頁面；「影像」的 `render.*` 選項取自唯讀的 `render.scalers`、`render.tonemappers`、`render.ditherers`；「快捷鍵」以 `PlayerAPI.bindings` 與 `UserSettings.defaultBindings` 列出每個鍵與 `input.conf` 的改動，經 `UserSettings.bind(_:to:)`、`resetBinding(_:)` 編輯；「模組」列出 `modules.list` 的開關、經 `ModuleInstaller` 安裝第三方模組（見[安裝](modules.md#安裝)）與模組的設定面板，`PlayerAPI` 只用於讀取這類設定檔看不到的值；側欄的搜尋由 `SettingsSearch` 比對各頁的設定名稱與鍵），只經 `UserSettings` 讀寫 `settings.json` 與 `input.conf`，不另存狀態（例外：「介面」的控制列位置重設寫入 App 的 defaults）；滑桿停止 0.3 秒才寫入，其他控制項立即寫入；檔案有語法錯誤時停用編輯。App 以 `Settings` scene 提供（⌘,），寬度固定、高度可調 |
| Now Playing／媒體鍵 | `FlowUI` 的 `NowPlaying` 把標題（檔名）、長度、位置、速率與播放狀態寫入 `MPNowPlayingInfoCenter`，在 `playback.path`、`playback.state`、`playback.duration`、`playback.rate`、`playback.tracks` 改變與 `seek`、`playbackRestart` 時更新；播放中不理會 `playback.position`，由系統依速率推算位置（PERF-04），暫停中它改變時（往前逐幀）才更新。播放中 seek 時維持播放、不更新（途中暫停才更新），到達後以新位置更新一次：途中顯示暫停會使 MediaRemoteUIService 與 WindowServer 忙數秒，seek 後的幀延遲顯示。`MPRemoteCommandCenter` 的播放、暫停、切換、前後跳 10 秒與拖曳位置轉成 `play`、`pause`、`seek`，未開啟媒體時停用。第一次開啟媒體前不碰兩者；App 啟動時建立 |
| 播放紀錄 | `FlowLibrary` 的 `PlaybackHistory` 觀察 `playback.path`、`playback.position`、`playback.state` 與 Event，把每個檔案的位置寫入 SwiftData（`~/Library/Application Support/dev.lanstar.flow/Library.store`，明確指定，不用未啟用 App Sandbox 時共用的 `default.store`）；App 開檔時以 `start(for:)` 查詢，作為 `LoadRequest.start`（行為見[播放紀錄](../settings.md#播放紀錄)）。另觀察 `PlaybackHistory.rememberedProperties`（同 mpv 的 `watch-later-options`，只取與檔案相關的可保存 Property），與 `settings.json` 的值（沒有時為預設值）不同的記為該檔案的單檔覆寫；`playback.path` 改變時（引擎建立 pipeline 之前）經 `FlowPlayer.replaceFileOverrides(_:)` 換成新檔案的，沒經 `start(for:)` 開啟的檔案（如 MCP）在讀到紀錄後才套用；套用造成的改變不記錄。store 在第一次開檔時於背景建立，`ModelContext` 由 `@ModelActor` 擁有，main actor 與播放執行緒都不做檔案 I/O；寫入依序進行，未寫入的同一檔案只保留最新一筆。位置與單檔覆寫分開寫入，互不覆蓋 |
| 歡迎視窗 | 未開啟媒體時的播放視窗（`Open…`、`Open URL…` 與最近播放），不另開 scene：維持單一視窗與啟動時 attach 一次的 video view。`PlayerView` 未開啟媒體時顯示 App 傳入的 placeholder，App 給 `FlowUI` 的 `WelcomeView`。`WelcomeView` 只接收值型別 `RecentFile` 的陣列與動作（開啟、開檔面板、移除、清除），不依賴 `FlowLibrary`（見[依賴方向](packages.md#依賴方向)）。`playback.path` 為 `nil`、`applicationDidFinishLaunching` 之後（`AppModel.isLaunched`），且沒有開檔中的請求（`AppModel.open` 起到 `PlayerModel.open` 返回）時才顯示：AppKit 在此之前送出啟動時要開的檔案與 `flow://open` 連結，故從 Finder、`flow` 啟動時不出現，不在 PERF-02 的路徑上；開檔失敗或 `stop` 後再出現。每次出現時以 `PlaybackHistory.recent(limit:)` 讀取依上次播放時間排序的前 20 筆（等未寫入的儲存完成；`Library.store` 不存在時回傳空陣列、不建立），不用 `NSDocumentController` 的最近文件，MCP 開啟的檔案也在其中；續播位置取 `PlaybackEntry.resumePosition`，與開檔的判斷一致。版面不隨視窗寬度切換，最寬同控制列並置中，只列檔名不列路徑：最近一筆在上方，整塊為按鈕，點擊或 Return 開啟（同 Finder 依播放紀錄續播）；其餘依上次播放的日期分段（今天、昨天、一週內的星期、更早），每列至多一項狀態（剩餘時間與進度、找不到或長度，播完的不標示）。這些列放在 `ScrollView` 的 `LazyVStack`，不用 `List`：`List` 每列是各有 hosting view 的 `NSTableView` cell，歡迎視窗與開檔後都多占約 2 MB。選取與按鍵由 `RecentFilesList` 自行處理，出現時取得焦點：點一下即選取、點兩下開啟，↑ ↓ 跨日期移動選取並捲到可見處，Esc 取消選取，Delete 移除並選取下一列；選取的列在列表有焦點且視窗為 key 時以強調色標示，否則為灰色。未選取列時 Return 屬上方的預設按鈕，選取後取消其 key equivalent（key equivalent 先於列表處理），Return 改開啟選取的列。文字只用 `.headline`（最近一筆的檔名、日期）、`.body`（其餘的檔名）與 `.subheadline`（狀態）。進度以 shape 繪製，不用每列一個 `NSProgressIndicator` 的 `ProgressView`。檔案是否存在在 GCD 執行緒依磁碟區（`/Volumes/` 下的名稱，其餘為開機磁碟）分批檢查，卡住的磁碟區（如離線的網路磁碟）只占一條執行緒；不存在的列淡化並標示，重新讀取時沿用上次的結果至檢查完成，只在改變時寫入。拖放檔案到播放視窗時顯示放開即播放的提示（`DropHighlight`，以 binding 讀取，拖曳不重建 `PlayerView`）。不顯示縮圖：每個檔案都須解碼，QuickLook 也讀不了 MKV 等格式。移除與清除經 `forget(_:)`、`forgetAll()`，先丟棄未寫入的儲存再刪除紀錄。空白處以 `WindowDragGesture` 移動視窗；選單的綁定項目在未開啟媒體而停用時不設 key equivalent，否則停用的項目仍會攔下 ↑ ↓ 與 Return |
| 關於 | `Flow › About Flow` 開啟 App 的 `Window` scene，內容為 `FlowUI` 的 `AboutView`：版本、版權，以及 `Contents/Resources/Licenses/` 的 `LICENSE` 與 `THIRD_PARTY_NOTICES.md`（開啟時在背景讀取，Markdown 只解析行內語法）；附 LGPL 元件原始碼所在的 GitHub Release 連結，可在 Finder 顯示該資料夾（含各函式庫的授權全文） |
| AI agent | `FlowMCP` 以 MCP tools 包裝 Command 與 Property，使用方式見 [`mcp.md`](../mcp.md) |
| 命令列 | `Contents/Helpers/flow`（`FlowCLITool`）只連結 `FlowCLI` 與 AppKit，播放器的程式都在 App。開檔時把 `OpenRequest` 編成 `flow://open` 連結，經 `NSWorkspace.open(_:withApplicationAt:configuration:)` 交給 Flow；App 在 `application(_:open:)` 以 `OpenRequest(url:)` 解碼，寫入 `window.fullscreen` 後以 `LoadRequest` 的 `start`、`paused` 開檔（沒有 `start` 時依播放紀錄）。連結網頁也能觸發，故只帶開檔參數。`--command` 經 `CommandClient` 連上 App 的 `CommandServer`（使用者暫存資料夾的 Unix socket，檢查對端 uid），每個連線一行指令、一行回覆，App 以 `PlayerAPI.execute(line:)` 執行，錯誤以 `failureMessage(for:)` 回覆。使用方式見 [`cli.md`](../cli.md) |
| 模組 | 經 `ModuleContext.player` 直接使用；自己的 Property、Command 與預設按鍵綁定經 `ModuleContext.vocabulary` 登記 |

- **視窗**：單一視窗，未開啟媒體時為歡迎視窗，開檔時依影片尺寸調整；`window.keep-aspect` 開啟時鎖定長寬比，否則影片置中並補黑邊；原生全螢幕。
- **開檔**：⌘O、拖放（檔案，或 scheme 在 `playback.schemes` 內的連結）、Finder「打開檔案的應用程式」、`flow` 與 `flow://open` 連結；不啟用 App Sandbox。
- **開啟網址**：`File › Open URL…`（⇧⌘O）與歡迎視窗的按鈕開啟 `FlowUI` 的 `OpenURLView`（sheet），只接受 scheme 在 `playback.schemes` 內、有 host 的 URL（`file` 除外），否則停用 Open 並列出可用的開頭；開啟同 ⌘O，依播放紀錄續播。
- **MCP**：`FlowMCP` 於 `http://127.0.0.1:17996/mcp` 提供 Streamable HTTP（不開 SSE 串流、不用 session），檢查 Host 與 Origin 以防 DNS rebinding；不另做 stdio helper，App 須先開啟。
- **授權**：`LICENSE` 與 `THIRD_PARTY_NOTICES.md` 等授權檔於建置時複製進 App bundle 的 `Resources/Licenses/`。

### 本地化

使用者看到的文字以 String Catalog（`Localizable.xcstrings`）本地化；開發語言為英文，另有繁體中文（`zh-Hant`）、簡體中文（`zh-Hans`）、日文（`ja`）、韓文（`ko`）、德文（`de`）、法文（`fr`）與西班牙文（`es`）。

- **位置**：catalog 放在使用該文字的 target：`FlowPlayerAPI`（`PlayerError` 訊息）、`FlowSettingsAPI`（`SettingsIssue`、`SettingsError` 訊息）、`FlowUI`（選單、控制列、統計 OSD 的標籤、設定視窗）、`FlowMac`（檔案選單、錯誤與設定問題的提示）。package 設 `defaultLocalization: "en"`，程式以 `#bundle` 指定所在的 bundle；`FlowUI` 的非 SwiftUI 文字經 `LocalizedStringResource.flowUI`。
- **語言**：系統的偏好語言中第一個 App 支援的語言，沒有則為英文；`-AppleLanguages '(zh-Hant)'` 可指定。package 的 bundle 跟隨 App bundle 的語言，App bundle 須含該語言（`FlowMac` 的 catalog），系統提供的選單項目也隨之本地化。
- **key**：英文原文即 key；給譯者的說明寫在 catalog 的 `comment`。新增語言時，每個 catalog 都要補齊翻譯，`FlowUITests` 檢查 `FlowUI` 的每個字串都有各語言的翻譯。
- **不翻譯**：Property 與 Command 名稱、Command 的用法與說明、按鍵綁定的指令（非內建的綁定在選單中顯示指令本身）、log、`PlayerError.detail`、元件 ID 與格式名稱（統計 OSD 的 `videotoolbox`、`p010`、`bt2020` 等）；MCP 的輸出一律為英文（`PlayerError.Code.message` 指定英文讀取）。

# 版本變更紀錄（Changelog）

本文件記錄 **SporeDesk App（孢控 Android 用戶端）** 的所有重要版本更新。格式參考 [Keep a Changelog](https://keepachangelog.com/zh-TW/1.1.0/)，版本號遵循語意化版本（Semantic Versioning）。

## [v1.2.2] - 2026-12-06

### 修正
- **修復 v1.2.1 音訊無聲與相位錯位**：`AudioPcmPlayer` 補上 4-byte 殘餘暫存（remainder buffer）避免跨封包丟棄位元組，改回 `WRITE_NON_BLOCKING` 消除阻塞 Rust 接收執行緒與搶鎖死鎖，並加入 Low-Latency 降級相容與 `ERROR_DEAD_OBJECT` 自動重建恢復。

### 新增功能
- **睡眠喚醒機制（Wake-on-LAN）**：新增 `WolService` 廣播 UDP Port 9 Magic Packet（連發 3 次），於首頁與遠端桌面設定面板提供「喚醒睡眠主機」、「設定喚醒 MAC」與「喚醒螢幕」操作。
- **手機休眠喚醒自動恢復**：`RemoteDesktopPage` 監聽 `AppLifecycleState.resumed`，手機休眠或切回前景時自動恢復連線與重啟音訊串流。

## [v1.2.1] - 2026-12-06

### 修正
- **修復解除靜音後聲音卡頓**：`AudioPcmPlayer` 改用原生 `AudioTrack.setVolume(0.0f / 1.0f)` 切換靜音，並改為 4-byte 幀對齊的 `WRITE_BLOCKING` 搭配 80ms 緩衝，消除停寫造成的 underrun 與切幀爆音。

## [v1.2.0] - 2026-12-05

### 新增功能與介面大改版
- **低延遲遠端音訊播放**：新增 Rust JNI 音訊接收與 Android 原生 `AudioTrack`（`PERFORMANCE_MODE_LOW_LATENCY`）立體聲播放，連線自動啟用並支援工具列一鍵靜音。
- **StarDesk 風格全螢幕介面與直覺操控**：
  - 移除左右固定黑邊條，全螢幕撐滿畫面，改用可自由拖曳的半透明懸浮控制球與頂部浮動工具列。
  - **更直覺的滑鼠模擬**：觸控板模式加入自然加速曲線、雙指輕點右鍵、雙指滾輪、長按震動拖曳；支援一鍵切換「觸控板／直點觸控／雙指縮放」三種模式，並提供可選半透明浮動滑鼠小膠囊。
  - **更人性的打字體驗**：原生系統鍵盤搭配桌機橫向快捷鍵列（`Esc`、`Tab`、`Win`、`Ctrl+C/V/Z/A`、`Alt+Tab`、方向鍵、`Enter`、退格）與可選自動補 Enter（`+⏎`）。

## [v1.1.0] - 2026-12-03

### 介面美化與體驗升級
- **全新專屬啟動圖示**：更換為「發光孢子菌絲 × 幾何菌蟻」高對比深色專屬 App 圖示（覆蓋 Android 全解析度 `mdpi` 至 `xxxhdpi`）。
- **精簡高質感首頁排版**：
  - 將裝置綁定（掃描 QR Code、手動貼碼）與硬體公鑰指紋資訊收納至右上角 `⋮` 選單，平常不佔首頁空間。
  - 採用極簡連線狀態條、翡翠綠微光漸層「進入遠端桌面」主按鈕、2×2 整齊快捷控制網格，以及獨立「遠端檢索」卡片（支援一鍵「搜電腦檔案」或「搜孢庫記憶」）。

### 修正
- **根治 Release 版遠端桌面閃退**：於 `android/app/build.gradle.kts` 明確關閉 Release 模式的 R8 混淆壓縮（`isMinifyEnabled = false`），避免 Rust JNI 回呼方法 `onH264Nal([B)V` 遭更名導致連線崩潰。

## [v1.0.1] - 2026-12-02

### 文件
- 將預設空白 Flutter 範本 `README.md` 替換為完整中英雙語架構與資安設計說明（涵蓋 P2P QUIC 金鑰綁定、Android Keystore 儲存、原生 `MediaCodec` 低延遲硬體解碼與遠端資安中樞功能）。

## [v1.0.0] - 2026-12-02

正式第一版（基準線）。

### 核心功能與規格
- **Flutter + Rust 原生混合架構**：透過 JNI 載入 `libsporedesk_client.so`（`iroh` QUIC 全雙工連線），並以 Android 原生 `MediaCodec`（`KEY_LOW_LATENCY`）直接硬體解碼至 Flutter `SurfaceTexture`。
- **零遮擋橫向操控介面**：針對 20:9 螢幕利用左右黑邊配置側邊控制鍵（左鍵／拖曳／中鍵／右鍵／縮放／FPS／打字／Enter／Backspace／選單／離開），中央 16:9 畫面 100% 無遮擋。
- **直覺觸控手勢與防誤觸**：支援滑動移動游標（含抗飄移限幅）、點擊、雙擊、長按拖曳自動放開、雙指捲動、螢幕常亮鎖定與 `PopScope` 防止側滑誤退。
- **即時文字輸入列**：一鍵開啟底部精簡輸入列，支援中文與 Unicode 直接貼上或送出並按 Enter。
- **孢子生態系行動中樞**：內建孢子總覽、遠端安全掃描、Podman 容器檢視與亞毫秒 SporeVault 語意搜尋。

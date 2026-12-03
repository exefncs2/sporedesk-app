# 版本變更紀錄（Changelog）

本文件記錄 **SporeDesk App（孢控 Android 用戶端）** 的所有重要版本更新。格式參考 [Keep a Changelog](https://keepachangelog.com/zh-TW/1.1.0/)，版本號遵循語意化版本（Semantic Versioning）。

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

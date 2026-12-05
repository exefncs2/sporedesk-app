//! 孢控（SporeDesk）Android 手機端 Rust FFI 核心（iroh 1.5 跨網免 IP 版）。
//! 與電腦端 sporedesk-host 共用完全一致之 iroh QUIC + postcard 純二進位協定與 0x00 實體歸零。

use std::ffi::{c_char, c_void, CStr};
use std::slice;
use std::sync::{Mutex, Once, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

static ANDROID_CTX_INIT: Once = Once::new();

/// 由 MainActivity.onCreate 透過 JNI 呼叫，初始化 Android Context 供 iroh / rustls 憑證驗證使用。
#[no_mangle]
pub extern "system" fn Java_tw_felix_sporedesk_1app_MainActivity_nativeInitAndroidContext(
    env: jni::JNIEnv,
    _class: jni::objects::JClass,
    context: jni::objects::JObject,
) {
    ANDROID_CTX_INIT.call_once(|| {
        if let Ok(vm) = env.get_java_vm() {
            if let Ok(global_ctx) = env.new_global_ref(context) {
                let vm_ptr = vm.get_java_vm_pointer() as *mut c_void;
                let ctx_ptr = global_ctx.as_raw() as *mut c_void;
                std::mem::forget(global_ctx);
                unsafe {
                    ndk_context::initialize_android_context(vm_ptr, ctx_ptr);
                }
            }
        }
    });
}

use base64::{engine::general_purpose::URL_SAFE_NO_PAD as B64URL, Engine};
use iroh::endpoint::presets;
use iroh::{Endpoint, PublicKey, SecretKey};
use rand_core::{OsRng, RngCore};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use zeroize::Zeroize;

const ALPN_PAIR: &[u8] = b"sporedesk/pair/1";
const ALPN_CTRL: &[u8] = b"sporedesk/ctrl/1";
const MAX_FRAME_BYTES: usize = 2 * 1024 * 1024;
const CONNECT_TIMEOUT_SECS: u64 = 15;
const IO_TIMEOUT_SECS: u64 = 10;

struct ActiveSession {
    ep: Endpoint,
    conn: iroh::endpoint::Connection,
}

struct LatestFrameSlot {
    seq: u64,
    width: u16,
    height: u16,
    jpeg: Vec<u8>,
    ended: bool,
    err: String,
}

impl Default for LatestFrameSlot {
    fn default() -> Self {
        Self {
            seq: 0,
            width: 0,
            height: 0,
            jpeg: Vec::new(),
            ended: false,
            err: String::new(),
        }
    }
}

static SHARED_RT: OnceLock<tokio::runtime::Runtime> = OnceLock::new();
static SESSION_CELL: OnceLock<Mutex<Option<ActiveSession>>> = OnceLock::new();
static LATEST_FRAME: OnceLock<Mutex<LatestFrameSlot>> = OnceLock::new();
static STREAM_TASK: OnceLock<Mutex<Option<tokio::task::JoinHandle<()>>>> = OnceLock::new();
static H264_TASK: OnceLock<Mutex<Option<tokio::task::JoinHandle<()>>>> = OnceLock::new();
static AUDIO_TASK: OnceLock<Mutex<Option<tokio::task::JoinHandle<()>>>> = OnceLock::new();

fn h264_task_mutex() -> &'static Mutex<Option<tokio::task::JoinHandle<()>>> {
    H264_TASK.get_or_init(|| Mutex::new(None))
}

fn audio_task_mutex() -> &'static Mutex<Option<tokio::task::JoinHandle<()>>> {
    AUDIO_TASK.get_or_init(|| Mutex::new(None))
}

fn stop_h264_task() {
    if let Ok(mut guard) = h264_task_mutex().lock() {
        if let Some(h) = guard.take() {
            h.abort();
        }
    }
}

fn stop_audio_task() {
    if let Ok(mut guard) = audio_task_mutex().lock() {
        if let Some(h) = guard.take() {
            h.abort();
        }
    }
}

fn latest_frame_mutex() -> &'static Mutex<LatestFrameSlot> {
    LATEST_FRAME.get_or_init(|| Mutex::new(LatestFrameSlot::default()))
}

fn stream_task_mutex() -> &'static Mutex<Option<tokio::task::JoinHandle<()>>> {
    STREAM_TASK.get_or_init(|| Mutex::new(None))
}

fn stop_stream_task() {
    if let Ok(mut guard) = stream_task_mutex().lock() {
        if let Some(h) = guard.take() {
            h.abort();
        }
    }
    if let Ok(mut f) = latest_frame_mutex().lock() {
        f.jpeg.as_mut_slice().zeroize();
        f.jpeg.clear();
        f.ended = true;
    }
}

fn shared_rt() -> Result<&'static tokio::runtime::Runtime, String> {
    if let Some(rt) = SHARED_RT.get() {
        return Ok(rt);
    }
    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(2)
        .enable_all()
        .build()
        .map_err(|e| format!("建立非同步執行期失敗：{e}"))?;
    let _ = SHARED_RT.set(rt);
    SHARED_RT
        .get()
        .ok_or_else(|| "無法取得非同步執行期".to_string())
}

fn session_mutex() -> &'static Mutex<Option<ActiveSession>> {
    SESSION_CELL.get_or_init(|| Mutex::new(None))
}

fn clone_active_conn() -> Result<iroh::endpoint::Connection, String> {
    let guard = session_mutex()
        .lock()
        .map_err(|_| "連線鎖定失敗".to_string())?;
    guard
        .as_ref()
        .map(|s| s.conn.clone())
        .ok_or_else(|| "尚未建立遠端桌面連線".to_string())
}

#[derive(Debug, Serialize, Deserialize)]
struct PairingQrPayload {
    v: u8,
    host_id: [u8; 32],
    pair_token: [u8; 32],
    expires_at: u64,
}

#[derive(Debug, Serialize, Deserialize)]
struct EncryptedPairingPayload {
    pair_token: [u8; 32],
    device_label: String,
}

#[derive(Debug, Serialize, Deserialize)]
enum ControlCommand {
    Ping,
    Status,
    PodmanPs,
    Bye,
    CaptureFrame {
        max_width: u16,
        quality: u8,
    },
    ClickAt {
        x_permille: u16,
        y_permille: u16,
        button: u8,
    },
    Scroll {
        dy: i16,
    },
    TypeText(String),
    SpecialKey(u8),
    MoveRel {
        dx: i16,
        dy: i16,
    },
    MouseButton {
        button: u8,
        mode: u8,
    },
    StartStream {
        max_width: u16,
        quality: u8,
    },
    SporeOverview,
    GuardScan,
    VaultSearch(String),
    StartH264Stream {
        width: u16,
        fps: u8,
        bitrate_kbps: u16,
    },
    StartAudioStream,
}

#[derive(Debug, Serialize, Deserialize)]
enum ControlReply {
    Pong,
    Status {
        peer_fingerprint: String,
        sporeflow_up: bool,
    },
    PodmanList(String),
    ByeWiped,
    Error(String),
    Frame {
        width: u16,
        height: u16,
        jpeg: Vec<u8>,
    },
    Ack,
    Text(String),
}

fn write_out_str(text: &str, out_buf: *mut u8, out_cap: usize) -> i32 {
    if out_buf.is_null() || out_cap == 0 {
        return -1;
    }
    let bytes = text.as_bytes();
    let n = bytes.len().min(out_cap);
    unsafe {
        std::ptr::copy_nonoverlapping(bytes.as_ptr(), out_buf, n);
    }
    n as i32
}

fn unix_now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

fn block_on<F: std::future::Future>(fut: F) -> Result<F::Output, String> {
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .map_err(|e| format!("建立非同步執行期失敗：{e}"))?;
    Ok(rt.block_on(fut))
}

/// 生成手機端專屬 Ed25519 靜態金鑰組（32B 私鑰 + 32B 公鑰）。
#[no_mangle]
pub extern "C" fn sporedesk_generate_keypair(out_priv: *mut u8, out_pub: *mut u8) -> i32 {
    if out_priv.is_null() || out_pub.is_null() {
        return -1;
    }
    let mut raw = [0u8; 32];
    OsRng.fill_bytes(&mut raw);
    let sk = SecretKey::from_bytes(&raw);
    let pub_bytes: [u8; 32] = *sk.public().as_bytes();
    unsafe {
        std::ptr::copy_nonoverlapping(raw.as_ptr(), out_priv, 32);
        std::ptr::copy_nonoverlapping(pub_bytes.as_ptr(), out_pub, 32);
    }
    raw.zeroize();
    0
}

/// 計算 32B 公鑰短指紋（SHA-256 前 8 hex）。
#[no_mangle]
pub extern "C" fn sporedesk_fingerprint(
    pub_key: *const u8,
    out_buf: *mut u8,
    out_cap: usize,
) -> i32 {
    if pub_key.is_null() {
        return -1;
    }
    let key = unsafe { slice::from_raw_parts(pub_key, 32) };
    let digest = Sha256::digest(key);
    let fp = format!(
        "{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}",
        digest[0], digest[1], digest[2], digest[3],
        digest[4], digest[5], digest[6], digest[7]
    );
    write_out_str(&fp, out_buf, out_cap)
}

/// 免 IP 跨網掃碼配對：解析 73B postcard QR 並透過 iroh QUIC 完成單機排他綁定。
#[no_mangle]
pub extern "C" fn sporedesk_pair(
    qr_uri_ptr: *const c_char,
    phone_priv_ptr: *const u8,
    device_label_ptr: *const c_char,
    out_host_id: *mut u8,
    err_buf: *mut u8,
    err_cap: usize,
) -> i32 {
    let res = (|| -> Result<[u8; 32], String> {
        if qr_uri_ptr.is_null()
            || phone_priv_ptr.is_null()
            || device_label_ptr.is_null()
            || out_host_id.is_null()
        {
            return Err("參數不可為空".to_string());
        }

        let qr_uri = unsafe { CStr::from_ptr(qr_uri_ptr) }
            .to_str()
            .map_err(|_| "QR 內容編碼錯誤".to_string())?
            .trim();
        let device_label = unsafe { CStr::from_ptr(device_label_ptr) }
            .to_str()
            .map_err(|_| "裝置名稱編碼錯誤".to_string())?
            .trim()
            .to_string();
        let mut priv_bytes = [0u8; 32];
        priv_bytes.copy_from_slice(unsafe { slice::from_raw_parts(phone_priv_ptr, 32) });

        let encoded = qr_uri
            .strip_prefix("sporedesk://i1/")
            .ok_or_else(|| "QR 格式不符（應以 sporedesk://i1/ 開頭）".to_string())?;
        let mut raw_qr = B64URL
            .decode(encoded)
            .map_err(|e| format!("Base64 解碼失敗：{e}"))?;
        let payload: PairingQrPayload =
            postcard::from_bytes(&raw_qr).map_err(|e| format!("postcard 解析失敗：{e}"))?;
        raw_qr.zeroize();

        if payload.v != 1 {
            priv_bytes.zeroize();
            return Err(format!("不支援的配對版本：{}", payload.v));
        }
        if unix_now() > payload.expires_at {
            priv_bytes.zeroize();
            return Err("配對 QR Code 已過期，請在電腦重新執行 sporedesk-host pair".to_string());
        }

        let host_pk = PublicKey::from_bytes(&payload.host_id)
            .map_err(|e| format!("主機公鑰格式錯誤：{e}"))?;
        let phone_sk = SecretKey::from_bytes(&priv_bytes);
        priv_bytes.zeroize();

        let fut_res = block_on(async move {
            let ep = Endpoint::builder(presets::N0)
                .secret_key(phone_sk)
                .bind()
                .await
                .map_err(|e| format!("啟動手機 iroh 端點失敗：{e}"))?;

            let conn = tokio::time::timeout(
                Duration::from_secs(CONNECT_TIMEOUT_SECS),
                ep.connect(host_pk, ALPN_PAIR),
            )
            .await
            .map_err(|_| "連線電腦配對逾時（請確認電腦已執行 sporedesk-host pair）".to_string())?
            .map_err(|e| format!("iroh 連線失敗：{e}"))?;

            let (mut send, mut recv) = conn
                .open_bi()
                .await
                .map_err(|e| format!("開啟加密串流失敗：{e}"))?;

            let req = EncryptedPairingPayload {
                pair_token: payload.pair_token,
                device_label,
            };
            let mut req_bin = postcard::to_allocvec(&req).map_err(|e| format!("{e}"))?;
            send.write_all(&req_bin)
                .await
                .map_err(|e| format!("傳送配對請求失敗：{e}"))?;
            req_bin.zeroize();
            send.finish().map_err(|e| format!("結束傳送失敗：{e}"))?;

            let mut resp = recv
                .read_to_end(16)
                .await
                .map_err(|e| format!("讀取主機回應失敗（配對碼可能無效）：{e}"))?;
            let ok = resp.len() == 1 && resp[0] == 0x01;
            resp.zeroize();

            conn.close(0u8.into(), b"");
            ep.close().await;

            if !ok {
                return Err("主機拒絕配對".to_string());
            }
            Ok(payload.host_id)
        })?;
        fut_res
    })();

    match res {
        Ok(host_id) => {
            unsafe {
                std::ptr::copy_nonoverlapping(host_id.as_ptr(), out_host_id, 32);
            }
            0
        }
        Err(msg) => {
            write_out_str(&msg, err_buf, err_cap);
            -1
        }
    }
}

/// 跨網免 IP 發送 1-byte postcard 加密控制指令（Wi-Fi / 5G 自動穿透），收送完立即 0x00 歸零。
#[no_mangle]
pub extern "C" fn sporedesk_send_cmd(
    host_id_ptr: *const u8,
    phone_priv_ptr: *const u8,
    cmd_id: u8,
    out_buf: *mut u8,
    out_cap: usize,
) -> i32 {
    let res = (|| -> Result<String, String> {
        if host_id_ptr.is_null() || phone_priv_ptr.is_null() {
            return Err("參數不可為空".to_string());
        }
        let mut host_id = [0u8; 32];
        host_id.copy_from_slice(unsafe { slice::from_raw_parts(host_id_ptr, 32) });
        let mut priv_bytes = [0u8; 32];
        priv_bytes.copy_from_slice(unsafe { slice::from_raw_parts(phone_priv_ptr, 32) });

        let cmd = match cmd_id {
            0 => ControlCommand::Ping,
            1 => ControlCommand::Status,
            2 => ControlCommand::PodmanPs,
            3 => ControlCommand::Bye,
            4 => ControlCommand::SporeOverview,
            5 => ControlCommand::GuardScan,
            _ => {
                priv_bytes.zeroize();
                return Err(format!("未知指令代碼：{cmd_id}"));
            }
        };

        let host_pk = PublicKey::from_bytes(&host_id)
            .map_err(|e| format!("主機公鑰錯誤：{e}"))?;
        let phone_sk = SecretKey::from_bytes(&priv_bytes);
        priv_bytes.zeroize();

        let fut_res = block_on(async move {
            let ep = Endpoint::builder(presets::N0)
                .secret_key(phone_sk)
                .bind()
                .await
                .map_err(|e| format!("啟動 iroh 失敗：{e}"))?;

            let conn = tokio::time::timeout(
                Duration::from_secs(CONNECT_TIMEOUT_SECS),
                ep.connect(host_pk, ALPN_CTRL),
            )
            .await
            .map_err(|_| "連線主機逾時（請確認電腦端 sporedesk-host serve 運行中）".to_string())?
            .map_err(|e| format!("無法連到主機：{e}"))?;

            let (mut send, mut recv) = conn
                .open_bi()
                .await
                .map_err(|e| format!("開啟加密串流失敗：{e}"))?;

            let mut cmd_bin = postcard::to_allocvec(&cmd).map_err(|e| format!("{e}"))?;
            send.write_all(&cmd_bin)
                .await
                .map_err(|e| format!("傳送指令失敗：{e}"))?;
            cmd_bin.zeroize();
            send.finish().map_err(|e| format!("{e}"))?;

            let mut resp_bin = recv
                .read_to_end(MAX_FRAME_BYTES)
                .await
                .map_err(|e| format!("讀取回應失敗（可能已被新手機踢出白名單）：{e}"))?;
            let reply: ControlReply =
                postcard::from_bytes(&resp_bin).map_err(|e| format!("解析二進位回應失敗：{e}"))?;
            resp_bin.zeroize();

            conn.close(0u8.into(), b"");
            ep.close().await;

            Ok(match reply {
                ControlReply::Pong => "PONG（iroh QUIC 跨網加密正常，槽位已 0x00 歸零）".to_string(),
                ControlReply::Status {
                    peer_fingerprint,
                    sporeflow_up,
                } => format!(
                    "主機線上（iroh 跨網直連）\n授權手機指紋：{peer_fingerprint}\n孢流 SporeFlow (:9090)：{}",
                    if sporeflow_up { "運行中 (UP)" } else { "未啟動 (DOWN)" }
                ),
                ControlReply::PodmanList(list) => {
                    if list.is_empty() {
                        "目前無運行中的 Podman 容器".to_string()
                    } else {
                        list
                    }
                }
                ControlReply::ByeWiped => "已安全斷線並歸零".to_string(),
                ControlReply::Error(e) => format!("主機回報錯誤：{e}"),
                ControlReply::Frame { width, height, .. } => {
                    format!("收到畫面影格 ({width}x{height})")
                }
                ControlReply::Ack => "OK".to_string(),
                ControlReply::Text(s) => s,
            })
        })?;
        fut_res
    })();

    match res {
        Ok(msg) => write_out_str(&msg, out_buf, out_cap),
        Err(err) => {
            let n = write_out_str(&err, out_buf, out_cap);
            if n > 0 { -n } else { -1 }
        }
    }
}

async fn exchange_on_conn(
    conn: &iroh::endpoint::Connection,
    cmd: &ControlCommand,
) -> Result<ControlReply, String> {
    let (mut send, mut recv) = tokio::time::timeout(
        Duration::from_secs(IO_TIMEOUT_SECS),
        conn.open_bi(),
    )
    .await
    .map_err(|_| "開啟串流逾時".to_string())?
    .map_err(|e| format!("開啟串流失敗：{e}"))?;

    let mut req_bin = postcard::to_allocvec(cmd).map_err(|e| format!("{e}"))?;
    send.write_all(&req_bin)
        .await
        .map_err(|e| format!("寫入指令失敗：{e}"))?;
    req_bin.zeroize();
    send.finish().map_err(|e| format!("結束寫入失敗：{e}"))?;

    let mut resp_bin = tokio::time::timeout(
        Duration::from_secs(IO_TIMEOUT_SECS),
        recv.read_to_end(MAX_FRAME_BYTES),
    )
    .await
    .map_err(|_| "等待主機回應逾時".to_string())?
    .map_err(|e| format!("讀取主機回應失敗：{e}"))?;

    let reply: ControlReply =
        postcard::from_bytes(&resp_bin).map_err(|e| format!("解析二進位回應失敗：{e}"))?;
    resp_bin.zeroize();
    Ok(reply)
}

fn close_existing_session(slot: &mut Option<ActiveSession>) {
    stop_stream_task();
    stop_h264_task();
    stop_audio_task();
    if let Some(ActiveSession { ep, conn }) = slot.take() {
        if let Ok(rt) = shared_rt() {
            rt.block_on(async {
                let _ = tokio::time::timeout(
                    Duration::from_secs(2),
                    exchange_on_conn(&conn, &ControlCommand::Bye),
                )
                .await;
                conn.close(0u8.into(), b"");
                ep.close().await;
            });
        }
    }
}

/// 建立遠端桌面持久 iroh QUIC 連線（單一連線全雙工多工傳輸畫面與滑鼠鍵盤事件）。
#[no_mangle]
pub extern "C" fn sporedesk_session_connect(
    host_id_ptr: *const u8,
    phone_priv_ptr: *const u8,
    err_buf: *mut u8,
    err_cap: usize,
) -> i32 {
    let res = (|| -> Result<(), String> {
        if host_id_ptr.is_null() || phone_priv_ptr.is_null() {
            return Err("參數不可為空".to_string());
        }
        let mut host_id = [0u8; 32];
        host_id.copy_from_slice(unsafe { slice::from_raw_parts(host_id_ptr, 32) });
        let mut priv_bytes = [0u8; 32];
        priv_bytes.copy_from_slice(unsafe { slice::from_raw_parts(phone_priv_ptr, 32) });

        let host_pk = PublicKey::from_bytes(&host_id)
            .map_err(|e| format!("主機公鑰錯誤：{e}"))?;
        let phone_sk = SecretKey::from_bytes(&priv_bytes);
        priv_bytes.zeroize();

        let rt = shared_rt()?;
        let (ep, conn) = rt.block_on(async move {
            let ep = Endpoint::builder(presets::N0)
                .secret_key(phone_sk)
                .bind()
                .await
                .map_err(|e| format!("啟動手機 iroh 端點失敗：{e}"))?;

            let conn = tokio::time::timeout(
                Duration::from_secs(CONNECT_TIMEOUT_SECS),
                ep.connect(host_pk, ALPN_CTRL),
            )
            .await
            .map_err(|_| "連線主機逾時（請確認電腦端 sporedesk-host serve 運行中）".to_string())?
            .map_err(|e| format!("無法連到主機：{e}"))?;

            Ok::<_, String>((ep, conn))
        })?;

        let mut guard = session_mutex()
            .lock()
            .map_err(|_| "連線鎖定失敗".to_string())?;
        close_existing_session(&mut guard);
        *guard = Some(ActiveSession { ep, conn });
        Ok(())
    })();

    match res {
        Ok(()) => 0,
        Err(msg) => {
            write_out_str(&msg, err_buf, err_cap);
            -1
        }
    }
}

/// 擷取一張主機 Wayland 桌面 JPEG 影格，回傳寫入 out_jpeg_buf 的位元組數（<0 表示失敗）。
#[no_mangle]
pub extern "C" fn sporedesk_session_grab_frame(
    max_width: u16,
    quality: u8,
    out_w: *mut u16,
    out_h: *mut u16,
    out_jpeg_buf: *mut u8,
    out_cap: usize,
    err_buf: *mut u8,
    err_cap: usize,
) -> i32 {
    let res = (|| -> Result<i32, String> {
        if out_w.is_null() || out_h.is_null() || out_jpeg_buf.is_null() || out_cap == 0 {
            return Err("輸出緩衝區無效".to_string());
        }
        let conn = clone_active_conn()?;
        let rt = shared_rt()?;
        let reply = rt.block_on(exchange_on_conn(
            &conn,
            &ControlCommand::CaptureFrame { max_width, quality },
        ))?;

        match reply {
            ControlReply::Frame {
                width,
                height,
                mut jpeg,
            } => {
                if jpeg.len() > out_cap {
                    let len = jpeg.len();
                    jpeg.zeroize();
                    return Err(format!("影格過大（{len} > {out_cap} bytes）"));
                }
                let n = jpeg.len();
                unsafe {
                    *out_w = width;
                    *out_h = height;
                    std::ptr::copy_nonoverlapping(jpeg.as_ptr(), out_jpeg_buf, n);
                }
                jpeg.zeroize();
                Ok(n as i32)
            }
            ControlReply::Error(e) => Err(format!("主機抓圖錯誤：{e}")),
            _ => Err("主機回傳非預期的影格格式".to_string()),
        }
    })();

    match res {
        Ok(n) => n,
        Err(msg) => {
            write_out_str(&msg, err_buf, err_cap);
            -1
        }
    }
}

/// 透過既有持久連線送出遠端滑鼠／滾輪／鍵盤／輕度休眠指令。
/// action_type: 0=左鍵點擊(a=x‰, b=y‰), 1=右鍵點擊(a=x‰, b=y‰), 2=滾輪(a=dy), 3=輸入文字(text_ptr), 4=特殊鍵(a=code)。
#[no_mangle]
pub extern "C" fn sporedesk_session_input(
    action_type: u8,
    a: i32,
    b: i32,
    text_ptr: *const c_char,
    err_buf: *mut u8,
    err_cap: usize,
) -> i32 {
    let res = (|| -> Result<(), String> {
        let cmd = match action_type {
            0 => ControlCommand::ClickAt {
                x_permille: a.clamp(0, 1000) as u16,
                y_permille: b.clamp(0, 1000) as u16,
                button: 0,
            },
            1 => ControlCommand::ClickAt {
                x_permille: a.clamp(0, 1000) as u16,
                y_permille: b.clamp(0, 1000) as u16,
                button: 1,
            },
            2 => ControlCommand::Scroll {
                dy: a.clamp(-10, 10) as i16,
            },
            3 => {
                if text_ptr.is_null() {
                    return Err("輸入文字不可為空".to_string());
                }
                let text = unsafe { CStr::from_ptr(text_ptr) }
                    .to_str()
                    .map_err(|_| "文字編碼錯誤".to_string())?
                    .to_string();
                ControlCommand::TypeText(text)
            }
            4 => ControlCommand::SpecialKey(a.clamp(0, 255) as u8),
            5 => ControlCommand::MoveRel {
                dx: a.clamp(-800, 800) as i16,
                dy: b.clamp(-800, 800) as i16,
            },
            6 => ControlCommand::MouseButton {
                button: a.clamp(0, 2) as u8,
                mode: b.clamp(0, 3) as u8,
            },
            _ => return Err(format!("未知輸入動作類型：{action_type}")),
        };

        let conn = clone_active_conn()?;
        let rt = shared_rt()?;
        let reply = rt.block_on(exchange_on_conn(&conn, &cmd))?;
        match reply {
            ControlReply::Ack | ControlReply::ByeWiped => Ok(()),
            ControlReply::Error(e) => Err(format!("主機執行失敗：{e}")),
            _ => Ok(()),
        }
    })();

    match res {
        Ok(()) => 0,
        Err(msg) => {
            write_out_str(&msg, err_buf, err_cap);
            -1
        }
    }
}

/// 啟動單向連續推流（主機連續推送，背景收流 task 直接覆寫最新槽位、舊幀即時 0x00 閱後即焚）。
#[no_mangle]
pub extern "C" fn sporedesk_stream_start(
    max_width: u16,
    quality: u8,
    err_buf: *mut u8,
    err_cap: usize,
) -> i32 {
    let res = (|| -> Result<(), String> {
        let conn = clone_active_conn()?;
        let rt = shared_rt()?;

        // 先停止舊推流 task 並重設狀態（切畫質時可無縫熱切）
        if let Ok(mut guard) = stream_task_mutex().lock() {
            if let Some(h) = guard.take() {
                h.abort();
            }
        }
        if let Ok(mut f) = latest_frame_mutex().lock() {
            f.ended = false;
            f.err.clear();
        }

        let handle = rt.spawn(async move {
            let stream_res: Result<(), String> = async {
                let (mut send, mut recv) = conn
                    .open_bi()
                    .await
                    .map_err(|e| format!("開啟推流通道失敗：{e}"))?;
                let cmd = ControlCommand::StartStream { max_width, quality };
                let mut req_bin = postcard::to_allocvec(&cmd).map_err(|e| format!("{e}"))?;
                send.write_all(&req_bin)
                    .await
                    .map_err(|e| format!("送出推流請求失敗：{e}"))?;
                req_bin.zeroize();
                send.finish().map_err(|e| format!("{e}"))?;

                let mut hdr = [0u8; 8];
                loop {
                    recv.read_exact(&mut hdr)
                        .await
                        .map_err(|e| format!("推流中斷：{e}"))?;
                    let w = u16::from_be_bytes([hdr[0], hdr[1]]);
                    let h = u16::from_be_bytes([hdr[2], hdr[3]]);
                    let len = u32::from_be_bytes([hdr[4], hdr[5], hdr[6], hdr[7]]) as usize;
                    if len == 0 || len > MAX_FRAME_BYTES {
                        continue;
                    }
                    let mut jpeg = vec![0u8; len];
                    recv.read_exact(&mut jpeg)
                        .await
                        .map_err(|e| format!("讀取推流影格失敗：{e}"))?;

                    // 單槽位覆蓋：舊影格立刻 0x00 歸零焚毀，永遠只保留最新一幀
                    if let Ok(mut slot) = latest_frame_mutex().lock() {
                        slot.jpeg.as_mut_slice().zeroize();
                        slot.jpeg = jpeg;
                        slot.width = w;
                        slot.height = h;
                        slot.seq = slot.seq.wrapping_add(1);
                    }
                }
            }
            .await;

            if let Err(msg) = stream_res {
                if let Ok(mut slot) = latest_frame_mutex().lock() {
                    slot.ended = true;
                    slot.err = msg;
                }
            }
        });

        if let Ok(mut guard) = stream_task_mutex().lock() {
            *guard = Some(handle);
        }
        Ok(())
    })();

    match res {
        Ok(()) => 0,
        Err(msg) => {
            write_out_str(&msg, err_buf, err_cap);
            -1
        }
    }
}

/// 零網路純記憶體輪詢最新影格槽位（<0.05ms，免每幀建 Isolate）。
/// 回傳：>0 為新影格 JPEG 長度；0 為尚無新影格；-1 為推流已中斷。
#[no_mangle]
pub extern "C" fn sporedesk_stream_poll(
    last_seq: u64,
    out_seq: *mut u64,
    out_w: *mut u16,
    out_h: *mut u16,
    out_jpeg_buf: *mut u8,
    out_cap: usize,
    err_buf: *mut u8,
    err_cap: usize,
) -> i32 {
    if out_seq.is_null() || out_w.is_null() || out_h.is_null() || out_jpeg_buf.is_null() {
        return -1;
    }
    let Ok(slot) = latest_frame_mutex().lock() else {
        return -1;
    };
    if slot.seq != last_seq && !slot.jpeg.is_empty() {
        let n = slot.jpeg.len();
        if n > out_cap {
            return 0;
        }
        unsafe {
            *out_seq = slot.seq;
            *out_w = slot.width;
            *out_h = slot.height;
            std::ptr::copy_nonoverlapping(slot.jpeg.as_ptr(), out_jpeg_buf, n);
        }
        return n as i32;
    }
    if slot.ended {
        write_out_str(&slot.err, err_buf, err_cap);
        return -1;
    }
    0
}

/// 零阻塞單向滑鼠相對移動（直接丟進背景 QUIC open_uni 射出，免等 Ack 來回 RTT、免開 Isolate）。
#[no_mangle]
pub extern "C" fn sporedesk_mouse_move_fast(dx: i32, dy: i32) -> i32 {
    let Ok(conn) = clone_active_conn() else {
        return -1;
    };
    let Ok(rt) = shared_rt() else {
        return -1;
    };
    let cmd = ControlCommand::MoveRel {
        dx: dx.clamp(-240, 240) as i16,
        dy: dy.clamp(-240, 240) as i16,
    };
    rt.spawn(async move {
        if let Ok(mut send) = conn.open_uni().await {
            if let Ok(mut bin) = postcard::to_allocvec(&cmd) {
                let _ = send.write_all(&bin).await;
                let _ = send.finish();
                bin.zeroize();
            }
        }
    });
    0
}

/// 跨網免 IP 查詢電腦端孢庫（SporeVault 1ms 語意搜尋），收送完立即 0x00 歸零。
#[no_mangle]
pub extern "C" fn sporedesk_vault_search(
    host_id_ptr: *const u8,
    phone_priv_ptr: *const u8,
    query_ptr: *const c_char,
    out_buf: *mut u8,
    out_cap: usize,
) -> i32 {
    let res = (|| -> Result<String, String> {
        if host_id_ptr.is_null() || phone_priv_ptr.is_null() || query_ptr.is_null() {
            return Err("參數不可為空".to_string());
        }
        let mut host_id = [0u8; 32];
        host_id.copy_from_slice(unsafe { slice::from_raw_parts(host_id_ptr, 32) });
        let mut priv_bytes = [0u8; 32];
        priv_bytes.copy_from_slice(unsafe { slice::from_raw_parts(phone_priv_ptr, 32) });
        let query = unsafe { CStr::from_ptr(query_ptr) }
            .to_str()
            .map_err(|_| "查詢字串編碼錯誤".to_string())?
            .trim()
            .to_string();
        if query.is_empty() {
            priv_bytes.zeroize();
            return Err("請輸入搜尋關鍵字或 #標籤".to_string());
        }

        let host_pk = PublicKey::from_bytes(&host_id)
            .map_err(|e| format!("主機公鑰錯誤：{e}"))?;
        let phone_sk = SecretKey::from_bytes(&priv_bytes);
        priv_bytes.zeroize();

        let fut_res = block_on(async move {
            let ep = Endpoint::builder(presets::N0)
                .secret_key(phone_sk)
                .bind()
                .await
                .map_err(|e| format!("啟動 iroh 失敗：{e}"))?;

            let conn = tokio::time::timeout(
                Duration::from_secs(CONNECT_TIMEOUT_SECS),
                ep.connect(host_pk, ALPN_CTRL),
            )
            .await
            .map_err(|_| "連線主機逾時（請確認 sporedesk-host serve 運行中）".to_string())?
            .map_err(|e| format!("無法連到主機：{e}"))?;

            let reply = exchange_on_conn(&conn, &ControlCommand::VaultSearch(query)).await?;
            conn.close(0u8.into(), b"");
            ep.close().await;

            Ok(match reply {
                ControlReply::Text(s) => s,
                ControlReply::Error(e) => format!("主機回報錯誤：{e}"),
                _ => "主機回傳非預期格式".to_string(),
            })
        })?;
        fut_res
    })();

    match res {
        Ok(msg) => write_out_str(&msg, out_buf, out_cap),
        Err(err) => {
            let n = write_out_str(&err, out_buf, out_cap);
            if n > 0 { -n } else { -1 }
        }
    }
}

/// 在 H.264 Annex-B 位元組流中搜尋下一個起始碼 (00 00 00 01 或 00 00 01)。
fn find_start_code(buf: &[u8], from: usize) -> Option<(usize, usize)> {
    if buf.len() < from + 3 {
        return None;
    }
    let mut i = from;
    while i + 3 <= buf.len() {
        if buf[i] == 0 && buf[i + 1] == 0 {
            if buf[i + 2] == 1 {
                return Some((i, 3));
            }
            if i + 4 <= buf.len() && buf[i + 2] == 0 && buf[i + 3] == 1 {
                return Some((i, 4));
            }
        }
        i += 1;
    }
    None
}

/// 由 MainActivity 透過 JNI 啟動 H.264 硬體解碼推流：切出每個 Annex-B NAL Unit 直接餵給 MediaCodec。
#[no_mangle]
pub extern "system" fn Java_tw_felix_sporedesk_1app_MainActivity_nativeStartH264Stream(
    env: jni::JNIEnv,
    _class: jni::objects::JClass,
    width: jni::sys::jint,
    fps: jni::sys::jint,
    bitrate_kbps: jni::sys::jint,
    callback: jni::objects::JObject,
) -> jni::sys::jint {
    let Ok(vm) = env.get_java_vm() else {
        return -1;
    };
    let Ok(cb_ref) = env.new_global_ref(callback) else {
        return -2;
    };
    let Ok(conn) = clone_active_conn() else {
        return -3;
    };
    let Ok(rt) = shared_rt() else {
        return -4;
    };

    stop_h264_task();
    stop_audio_task();
    let w = width.clamp(640, 1920) as u16;
    let f = fps.clamp(15, 60) as u8;
    let br = bitrate_kbps.clamp(500, 8000) as u16;

    let handle = rt.spawn(async move {
        let stream_res: Result<(), String> = async {
            let (mut send, mut recv) = conn
                .open_bi()
                .await
                .map_err(|e| format!("開啟 H.264 串流失敗：{e}"))?;
            let cmd = ControlCommand::StartH264Stream {
                width: w,
                fps: f,
                bitrate_kbps: br,
            };
            let mut req_bin = postcard::to_allocvec(&cmd).map_err(|e| format!("{e}"))?;
            send.write_all(&req_bin)
                .await
                .map_err(|e| format!("送出 H.264 請求失敗：{e}"))?;
            req_bin.zeroize();
            send.finish().map_err(|e| format!("{e}"))?;

            let mut acc: Vec<u8> = Vec::with_capacity(256 * 1024);
            let mut tmp = vec![0u8; 32 * 1024];

            loop {
                let n = match recv.read(&mut tmp).await {
                    Ok(Some(n)) if n > 0 => n,
                    Ok(_) => break,
                    Err(e) => return Err(format!("H.264 讀取中斷：{e}")),
                };
                acc.extend_from_slice(&tmp[..n]);
                tmp[..n].zeroize();

                // 切出所有完整 NAL Unit 並即時透過 JNI 餵給 MediaCodec
                while let Some((start, sc_len)) = find_start_code(&acc, 0) {
                    if let Some((next_start, _)) = find_start_code(&acc, start + sc_len) {
                        let mut nal = acc[start..next_start].to_vec();
                        acc.drain(..next_start);
                        if nal.len() > 4 {
                            if let Ok(mut jenv) = vm.attach_current_thread() {
                                if let Ok(jarr) = jenv.byte_array_from_slice(&nal) {
                                    let _ = jenv.call_method(
                                        cb_ref.as_obj(),
                                        "onH264Nal",
                                        "([B)V",
                                        &[jni::objects::JValue::Object(&jarr.into())],
                                    );
                                }
                            }
                        }
                        nal.as_mut_slice().zeroize();
                    } else {
                        if start > 0 {
                            acc.drain(..start);
                        }
                        break;
                    }
                }
                if acc.len() > 2 * 1024 * 1024 {
                    acc.as_mut_slice().zeroize();
                    acc.clear();
                }
            }
            acc.as_mut_slice().zeroize();
            Ok(())
        }
        .await;

        if let Err(msg) = stream_res {
            if let Ok(mut jenv) = vm.attach_current_thread() {
                if let Ok(jmsg) = jenv.new_string(&msg) {
                    let _ = jenv.call_method(
                        cb_ref.as_obj(),
                        "onH264Ended",
                        "(Ljava/lang/String;)V",
                        &[jni::objects::JValue::Object(&jmsg.into())],
                    );
                }
            }
        }
    });

    if let Ok(mut guard) = h264_task_mutex().lock() {
        *guard = Some(handle);
    }
    0
}

/// 停止背景 H.264 串流接收。
#[no_mangle]
pub extern "system" fn Java_tw_felix_sporedesk_1app_MainActivity_nativeStopH264Stream(
    _env: jni::JNIEnv,
    _class: jni::objects::JClass,
) {
    stop_h264_task();
}

/// 啟動低延遲 PCM 音訊串流（48kHz / 2ch / s16le）並直接透過 JNI 回呼給 Android AudioTrack。
#[no_mangle]
pub extern "system" fn Java_tw_felix_sporedesk_1app_MainActivity_nativeStartAudioStream(
    env: jni::JNIEnv,
    _class: jni::objects::JClass,
    callback: jni::objects::JObject,
) -> jni::sys::jint {
    let Ok(vm) = env.get_java_vm() else {
        return -1;
    };
    let Ok(cb_ref) = env.new_global_ref(callback) else {
        return -2;
    };
    let Ok(conn) = clone_active_conn() else {
        return -3;
    };
    let Ok(rt) = shared_rt() else {
        return -4;
    };

    stop_audio_task();

    let handle = rt.spawn(async move {
        let stream_res: Result<(), String> = async {
            let (mut send, mut recv) = conn
                .open_bi()
                .await
                .map_err(|e| format!("開啟音訊串流失敗：{e}"))?;
            let cmd = ControlCommand::StartAudioStream;
            let mut req_bin = postcard::to_allocvec(&cmd).map_err(|e| format!("{e}"))?;
            send.write_all(&req_bin)
                .await
                .map_err(|e| format!("送出音訊請求失敗：{e}"))?;
            req_bin.zeroize();
            send.finish().map_err(|e| format!("{e}"))?;

            let mut tmp = vec![0u8; 3840];
            loop {
                let n = match recv.read(&mut tmp).await {
                    Ok(Some(n)) if n > 0 => n,
                    Ok(_) => break,
                    Err(e) => return Err(format!("音訊讀取中斷：{e}")),
                };
                if let Ok(mut jenv) = vm.attach_current_thread() {
                    if let Ok(jarr) = jenv.byte_array_from_slice(&tmp[..n]) {
                        let _ = jenv.call_method(
                            cb_ref.as_obj(),
                            "onAudioPcm",
                            "([B)V",
                            &[jni::objects::JValue::Object(&jarr.into())],
                        );
                    }
                }
                tmp[..n].zeroize();
            }
            Ok(())
        }
        .await;

        if let Err(msg) = stream_res {
            if let Ok(mut jenv) = vm.attach_current_thread() {
                if let Ok(jmsg) = jenv.new_string(&msg) {
                    let _ = jenv.call_method(
                        cb_ref.as_obj(),
                        "onAudioEnded",
                        "(Ljava/lang/String;)V",
                        &[jni::objects::JValue::Object(&jmsg.into())],
                    );
                }
            }
        }
    });

    if let Ok(mut guard) = audio_task_mutex().lock() {
        *guard = Some(handle);
    }
    0
}

/// 停止背景音訊串流接收。
#[no_mangle]
pub extern "system" fn Java_tw_felix_sporedesk_1app_MainActivity_nativeStopAudioStream(
    _env: jni::JNIEnv,
    _class: jni::objects::JClass,
) {
    stop_audio_task();
}

/// 安全關閉遠端桌面持久連線（發送 Bye 並釋放端點）。
#[no_mangle]
pub extern "C" fn sporedesk_session_close() -> i32 {
    if let Ok(mut guard) = session_mutex().lock() {
        close_existing_session(&mut guard);
        0
    } else {
        -1
    }
}

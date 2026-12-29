//! Native macOS ScreenCaptureKit + AVAssetWriter recorder FFI bridge.
//!
//! Captures displays, windows, and regions at true 2x Retina pixel resolution using
//! Apple's `ScreenCaptureKit` and encodes single-pass hardware H.264/HEVC MP4 files
//! via `AVAssetWriter` + VideoToolbox, eliminating WebKit MediaRecorder 1x scaling
//! and FFmpeg double-encoding.

use serde::{Deserialize, Serialize};
use std::ffi::{CStr, CString};
use std::os::raw::{c_char, c_void};
use std::sync::{Mutex, OnceLock};
use tauri::Emitter;

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct AudioInputDevice {
    pub id: String,
    pub label: String,
    pub is_default: bool,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CapturePickResult {
    pub ok: bool,
    #[serde(default)]
    pub cancelled: bool,
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub scale_factor: Option<f64>,
    pub screenshot_data_url: Option<String>,
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NativeRegionRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NativeStartResult {
    pub ok: bool,
    pub width: Option<u32>,
    pub height: Option<u32>,
    pub fps: Option<u32>,
    pub codec: Option<String>,
    pub webcam_active: Option<bool>,
    pub error: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct NativeStopResponse {
    pub ok: bool,
    pub path: Option<String>,
    pub frames_written: Option<u64>,
    pub error: Option<String>,
}

#[cfg(target_os = "macos")]
mod ffi {
    use std::os::raw::{c_char, c_void};

    pub type StoppedCallback = Option<extern "C" fn(*mut c_void, *const c_char)>;

    extern "C" {
        pub fn vo_free_string(ptr: *mut c_char);
        pub fn vo_native_capture_supported() -> bool;
        pub fn vo_list_audio_inputs() -> *mut c_char;
        pub fn vo_pick_capture_source(mode: *const c_char, capture_screenshot: bool) -> *mut c_char;
        pub fn vo_cancel_picker();
        pub fn vo_start_recording(
            output_path: *const c_char,
            audio_device_id: *const c_char,
            webcam_enabled: bool,
            webcam_position: *const c_char,
            has_region: bool,
            region_x: f64,
            region_y: f64,
            region_w: f64,
            region_h: f64,
            on_stopped: StoppedCallback,
            on_stopped_ctx: *mut c_void,
        ) -> *mut c_char;
        pub fn vo_pause_recording() -> bool;
        pub fn vo_resume_recording() -> bool;
        pub fn vo_set_webcam_position(position: *const c_char);
        pub fn vo_stop_recording() -> *mut c_char;
        pub fn vo_cancel_recording();
    }
}

static STOPPED_APP_HANDLE: OnceLock<Mutex<Option<tauri::AppHandle>>> = OnceLock::new();

fn app_handle_slot() -> &'static Mutex<Option<tauri::AppHandle>> {
    STOPPED_APP_HANDLE.get_or_init(|| Mutex::new(None))
}

#[cfg(target_os = "macos")]
extern "C" fn on_native_stream_stopped(_ctx: *mut c_void, reason_ptr: *const c_char) {
    let reason = if reason_ptr.is_null() {
        "Screen sharing was stopped".to_string()
    } else {
        unsafe { CStr::from_ptr(reason_ptr) }
            .to_string_lossy()
            .into_owned()
    };
    log::warn!("[native_recorder] Screen stream stopped externally: {reason}");
    if let Ok(guard) = app_handle_slot().lock() {
        if let Some(app) = guard.as_ref() {
            let _ = app.emit("native-recording-stopped", reason);
        }
    }
}

/// Convert an owned C string returned by Swift into a Rust `String` and free it.
#[cfg(target_os = "macos")]
unsafe fn take_c_string(ptr: *mut c_char) -> Result<String, String> {
    if ptr.is_null() {
        return Err("Native recorder returned null response".to_string());
    }
    let text = CStr::from_ptr(ptr).to_string_lossy().into_owned();
    ffi::vo_free_string(ptr);
    Ok(text)
}

pub fn is_supported() -> bool {
    #[cfg(target_os = "macos")]
    {
        unsafe { ffi::vo_native_capture_supported() }
    }
    #[cfg(not(target_os = "macos"))]
    {
        false
    }
}

pub fn list_audio_inputs() -> Result<Vec<AudioInputDevice>, String> {
    #[cfg(target_os = "macos")]
    {
        let raw = unsafe { take_c_string(ffi::vo_list_audio_inputs()) }?;
        serde_json::from_str(&raw)
            .map_err(|e| format!("Failed to parse audio devices: {e}"))
    }
    #[cfg(not(target_os = "macos"))]
    {
        Ok(Vec::new())
    }
}

pub fn pick_capture_source(mode: &str, capture_screenshot: bool) -> Result<CapturePickResult, String> {
    #[cfg(target_os = "macos")]
    {
        let mode_c = CString::new(mode).map_err(|_| "Invalid capture mode".to_string())?;
        let raw = unsafe {
            take_c_string(ffi::vo_pick_capture_source(mode_c.as_ptr(), capture_screenshot))
        }?;
        let res: CapturePickResult = serde_json::from_str(&raw)
            .map_err(|e| format!("Failed to parse capture picker result: {e}"))?;
        if !res.ok {
            return Err(res.error.unwrap_or_else(|| "Screen selection failed".to_string()));
        }
        Ok(res)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (mode, capture_screenshot);
        Err("Native screen capture is only supported on macOS".to_string())
    }
}

pub fn cancel_picker() {
    #[cfg(target_os = "macos")]
    unsafe {
        ffi::vo_cancel_picker();
    }
}

pub fn start_recording(
    app: tauri::AppHandle,
    output_path: &str,
    audio_device_id: Option<&str>,
    webcam_enabled: bool,
    webcam_position: &str,
    region_rect: Option<&NativeRegionRect>,
) -> Result<NativeStartResult, String> {
    #[cfg(target_os = "macos")]
    {
        if let Ok(mut guard) = app_handle_slot().lock() {
            *guard = Some(app);
        }

        let path_c = CString::new(output_path).map_err(|_| "Invalid output path".to_string())?;
        let audio_c = match audio_device_id.filter(|s| !s.is_empty()) {
            Some(id) => Some(CString::new(id).map_err(|_| "Invalid audio device ID".to_string())?),
            None => None,
        };
        let pos_c = CString::new(webcam_position).map_err(|_| "Invalid webcam position".to_string())?;

        let (has_region, rx, ry, rw, rh) = match region_rect {
            Some(r) => (true, r.x, r.y, r.width, r.height),
            None => (false, 0.0, 0.0, 0.0, 0.0),
        };

        let raw = unsafe {
            take_c_string(ffi::vo_start_recording(
                path_c.as_ptr(),
                audio_c.as_ref().map_or(std::ptr::null(), |s| s.as_ptr()),
                webcam_enabled,
                pos_c.as_ptr(),
                has_region,
                rx,
                ry,
                rw,
                rh,
                Some(on_native_stream_stopped),
                std::ptr::null_mut(),
            ))
        }?;

        let res: NativeStartResult = serde_json::from_str(&raw)
            .map_err(|e| format!("Failed to parse start recording response: {e}"))?;
        if !res.ok {
            return Err(res.error.unwrap_or_else(|| "Failed to start native recording".to_string()));
        }
        log::info!(
            "[native_recorder] Started: {}x{} @ {}fps ({}), webcam={}",
            res.width.unwrap_or(0),
            res.height.unwrap_or(0),
            res.fps.unwrap_or(0),
            res.codec.as_deref().unwrap_or("unknown"),
            res.webcam_active.unwrap_or(false),
        );
        Ok(res)
    }
    #[cfg(not(target_os = "macos"))]
    {
        let _ = (app, output_path, audio_device_id, webcam_enabled, webcam_position, region_rect);
        Err("Native screen capture is only supported on macOS".to_string())
    }
}

pub fn pause_recording() -> bool {
    #[cfg(target_os = "macos")]
    {
        unsafe { ffi::vo_pause_recording() }
    }
    #[cfg(not(target_os = "macos"))]
    {
        false
    }
}

pub fn resume_recording() -> bool {
    #[cfg(target_os = "macos")]
    {
        unsafe { ffi::vo_resume_recording() }
    }
    #[cfg(not(target_os = "macos"))]
    {
        false
    }
}

pub fn set_webcam_position(position: &str) {
    #[cfg(target_os = "macos")]
    if let Ok(pos_c) = CString::new(position) {
        unsafe { ffi::vo_set_webcam_position(pos_c.as_ptr()) };
    }
    #[cfg(not(target_os = "macos"))]
    let _ = position;
}

pub fn stop_recording() -> Result<String, String> {
    #[cfg(target_os = "macos")]
    {
        let raw = unsafe { take_c_string(ffi::vo_stop_recording()) }?;
        let res: NativeStopResponse = serde_json::from_str(&raw)
            .map_err(|e| format!("Failed to parse stop recording response: {e}"))?;
        if !res.ok {
            return Err(res.error.unwrap_or_else(|| "Failed to stop recording".to_string()));
        }
        let path = res.path.ok_or_else(|| "Missing output path from native recorder".to_string())?;
        log::info!(
            "[native_recorder] Stopped: {} ({} video frames)",
            path,
            res.frames_written.unwrap_or(0),
        );
        Ok(path)
    }
    #[cfg(not(target_os = "macos"))]
    {
        Err("Native screen capture is only supported on macOS".to_string())
    }
}

pub fn cancel_recording() {
    #[cfg(target_os = "macos")]
    unsafe {
        ffi::vo_cancel_recording();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn native_capture_support_check_runs_without_panicking() {
        let supported = is_supported();
        #[cfg(target_os = "macos")]
        {
            // CI macos-latest and modern dev Macs run macOS 14+
            let _ = supported;
        }
        #[cfg(not(target_os = "macos"))]
        {
            assert!(!supported);
        }
    }

    #[test]
    fn list_audio_inputs_returns_valid_json_list() {
        let devices = list_audio_inputs().expect("list_audio_inputs should succeed");
        for dev in &devices {
            assert!(!dev.id.is_empty(), "audio device id should not be empty");
            assert!(!dev.label.is_empty(), "audio device label should not be empty");
        }
    }

    #[test]
    fn pause_resume_and_cancel_are_safe_when_idle() {
        assert!(!pause_recording());
        assert!(!resume_recording());
        set_webcam_position("bottom-left");
        cancel_picker();
        cancel_recording();
    }

    #[test]
    fn stop_recording_when_idle_returns_error() {
        let err = stop_recording().unwrap_err();
        assert!(
            err.to_lowercase().contains("no active recording") || err.contains("macOS"),
            "unexpected error: {err}"
        );
    }
}

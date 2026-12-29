mod audio_split;
mod commands;
mod config;
mod conversion;
mod elevenlabs;
mod ffmpeg;
mod google_drive;
mod library;
mod local_tts;
mod models;
mod native_recorder;
mod pipeline;
mod prerequisites;
mod secrets;
pub mod sidecar;
mod tts_provider;

use commands::recording;
use commands::window;
use tauri::Manager;

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    tauri::Builder::default()
        .plugin(tauri_plugin_shell::init())
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_fs::init())
        .plugin(tauri_plugin_global_shortcut::Builder::new().build())
        .setup(|app| {
            app.handle().plugin(
                tauri_plugin_log::Builder::default()
                    .level(log::LevelFilter::Info)
                    .build(),
            )?;

            // Check prerequisites on startup
            let ffmpeg_ok = prerequisites::check_ffmpeg();
            if !ffmpeg_ok {
                log::error!("ffmpeg not found on system PATH");
            }

            // Initialize config cache, sidecar state, and shared HTTP client
            app.manage(config::ConfigCache::new());
            app.manage(sidecar::SidecarState::default());
            app.manage(conversion::ConversionRuns::default());
            app.manage(local_tts::HttpClient {
                client: reqwest::Client::builder()
                    .pool_max_idle_per_host(5)
                    .build()
                    .expect("Failed to build HTTP client"),
            });

            // Clean up stale recording artifacts from previous sessions (>1 hour old)
            commands::recording::cleanup_stale_recordings(
                std::time::Duration::from_secs(3600),
            );

            // Sidecar starts lazily on first ensure_running() call

            Ok(())
        })
        .invoke_handler(tauri::generate_handler![
            prerequisites::check_prerequisites,
            config::get_config,
            config::save_config,
            recording::save_recording_chunk,
            recording::finalize_recording,
            recording::native_capture_supported,
            recording::list_audio_inputs,
            recording::native_pick_capture_source,
            recording::native_cancel_picker,
            recording::native_start_recording,
            recording::native_pause_recording,
            recording::native_resume_recording,
            recording::native_set_webcam_position,
            recording::native_stop_recording,
            recording::native_cancel_recording,
            recording::get_temp_dir,
            recording::read_file_bytes,
            window::create_widget_window,
            window::close_widget_window,
            pipeline::process_recording,
            pipeline::reconvert_recording,
            conversion::cancel_conversion,
            elevenlabs::test_api_key,
            local_tts::test_local_connection,
            local_tts::list_local_voices,
            local_tts::check_model_status,
            local_tts::extract_youtube_audio,
            local_tts::poll_generation,
            local_tts::get_generation_audio,
            local_tts::sidecar_fetch,
            local_tts::sidecar_upload,
            sidecar::get_sidecar_status,
            models::download_model,
            models::delete_model,
            models::get_models_disk_usage,
            google_drive::google_drive_connect,
            google_drive::google_drive_disconnect,
            google_drive::upload_to_drive,
            library::list_recordings,
            library::generate_thumbnail,
            library::delete_recording,
            library::rename_recording,
            library::open_in_system,
            library::reveal_in_finder,
        ])
        .run(tauri::generate_context!())
        .expect("error while running tauri application");
}

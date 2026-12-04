//! Auto-update platform helpers and installer execution.
//!
//! The checking and downloading logic is handled by `gemacast_core::updater`.

use std::path::Path;

/// Returns the `updater.json` platform key for the current build target.
pub fn platform_key() -> Option<&'static str> {
    #[cfg(all(target_os = "windows", target_arch = "x86_64"))]
    return Some("windows-x86_64");

    #[cfg(all(target_os = "windows", target_arch = "aarch64"))]
    return Some("windows-aarch64");

    #[cfg(all(target_os = "macos", target_arch = "x86_64"))]
    return Some("darwin-x86_64");

    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    return Some("darwin-aarch64");

    #[cfg(all(target_os = "linux", target_arch = "x86_64"))]
    return Some("linux-x86_64");

    #[cfg(all(target_os = "linux", target_arch = "aarch64"))]
    return Some("linux-aarch64");

    #[cfg(not(any(
        all(target_os = "windows", target_arch = "x86_64"),
        all(target_os = "windows", target_arch = "aarch64"),
        all(target_os = "macos", target_arch = "x86_64"),
        all(target_os = "macos", target_arch = "aarch64"),
        all(target_os = "linux", target_arch = "x86_64"),
        all(target_os = "linux", target_arch = "aarch64")
    )))]
    return None;
}

#[cfg(target_os = "linux")]
fn replace_binary_atomically(installer_path: &Path, target_path: &Path) -> Result<(), String> {
    use std::fs::{self, OpenOptions};
    use std::io;
    use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
    use std::time::{SystemTime, UNIX_EPOCH};

    let parent = target_path
        .parent()
        .filter(|path| !path.as_os_str().is_empty())
        .unwrap_or_else(|| Path::new("."));
    let file_name = target_path
        .file_name()
        .ok_or_else(|| "The installed executable path has no file name".to_string())?;
    let stamp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_nanos();
    let temporary_path = parent.join(format!(
        ".{}.gemacast-update-{}-{stamp}.tmp",
        file_name.to_string_lossy(),
        std::process::id()
    ));

    let mut source = fs::File::open(installer_path)
        .map_err(|error| format!("Failed to open downloaded update: {error}"))?;
    let mut options = OpenOptions::new();
    options.write(true).create_new(true).mode(0o600);
    let mut staged = options.open(&temporary_path).map_err(|error| {
        format!(
            "Failed to create staged executable at {}: {error}",
            temporary_path.display()
        )
    })?;

    let stage_result = io::copy(&mut source, &mut staged)
        .map(|_| ())
        .and_then(|_| staged.set_permissions(fs::Permissions::from_mode(0o755)))
        .and_then(|_| staged.sync_all());
    if let Err(error) = stage_result {
        drop(staged);
        let _ = fs::remove_file(&temporary_path);
        return Err(format!("Failed to stage the new executable: {error}"));
    }
    drop(staged);

    if let Err(error) = fs::rename(&temporary_path, target_path) {
        let _ = fs::remove_file(&temporary_path);
        return Err(format!(
            "Failed to atomically replace binary at {}: {error}",
            target_path.display()
        ));
    }

    Ok(())
}

/// Launch the downloaded installer and return whether the caller should exit.
///
/// On Windows this opens the `.msi` with the default handler.
/// On macOS it opens the `.dmg`.
/// On Linux it replaces the current AppImage binary and restarts.
///
/// Returns `Ok(true)` when the caller **must** exit the process immediately
/// (Linux: the new binary has already been spawned), or `Ok(false)` when the
/// installer was launched asynchronously and the caller should exit after a
/// small delay.
pub fn install_update(installer_path: &Path) -> Result<bool, String> {
    #[cfg(target_os = "linux")]
    {
        use std::path::PathBuf;

        // Resolve symlinks before the replacement so the staged file replaces
        // the actual AppImage/executable rather than a symlink entry.
        let target_path = if let Some(appimage_path) = std::env::var_os("APPIMAGE") {
            PathBuf::from(appimage_path)
        } else {
            std::env::current_exe()
                .map_err(|error| format!("Failed to locate the current executable: {error}"))?
        };
        let target_path = target_path.canonicalize().map_err(|error| {
            format!(
                "Failed to resolve installed executable {}: {error}",
                target_path.display()
            )
        })?;
        if !target_path.is_file() {
            return Err(format!(
                "Installed executable is not a regular file: {}",
                target_path.display()
            ));
        }

        // Copy to a private staging file beside the running executable, then
        // rename atomically. In-place copy can fail with ETXTBSY on Linux.
        replace_binary_atomically(installer_path, &target_path)?;

        gemacast_core::process::quiet_command(target_path.clone())
            .spawn()
            .map_err(|error| format!("Updated binary was replaced but could not be restarted: {error}"))?;

        Ok(true)
    }

    #[cfg(not(target_os = "linux"))]
    {
        // Windows (.msi) / macOS (.dmg) — open with the system handler.
        open::that(installer_path).map_err(|e| format!("Failed to open installer: {e}"))?;
        // The installer runs asynchronously; the caller should exit after a delay.
        Ok(false)
    }
}

/// Delete the downloaded installer file (used when the user cancels).
pub fn cleanup_update(installer_path: &Path) {
    match std::fs::remove_file(installer_path) {
        Ok(_) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => {
            tracing::warn!(
                "Failed to clean up downloaded installer at {}: {}",
                installer_path.display(),
                e
            );
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn platform_key_is_not_empty() {
        if let Some(key) = platform_key() {
            assert!(!key.is_empty());
        }
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn binary_replacement_stages_and_atomically_publishes_executable() {
        use std::os::unix::fs::PermissionsExt;
        use std::time::{SystemTime, UNIX_EPOCH};

        let stamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let directory = std::env::temp_dir().join(format!(
            "gemacast-updater-replace-{}-{stamp}",
            std::process::id()
        ));
        std::fs::create_dir(&directory).unwrap();

        let source = directory.join("new.AppImage");
        let target = directory.join("gemacast-pc");
        std::fs::write(&source, b"verified new executable").unwrap();
        std::fs::write(&target, b"old running executable").unwrap();

        replace_binary_atomically(&source, &target).unwrap();

        assert_eq!(
            std::fs::read(&target).unwrap(),
            b"verified new executable"
        );
        assert_eq!(
            std::fs::metadata(&target).unwrap().permissions().mode() & 0o777,
            0o755
        );

        std::fs::remove_dir_all(directory).unwrap();
    }
}

//! User folder browser and traversal-safe managed directory validation.
//!
//! Ordinary local user navigation starts at the logged-in user's home directory
//! (never hardcoded `/home/cyber`). Managed directories (`Projects`, `Games`,
//! `Captures`) reject traversal and symlink escapes.

use std::fmt;
use std::fs;
use std::path::{Component, Path, PathBuf};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DirEntryInfo {
    pub name: String,
    pub path: PathBuf,
    pub is_dir: bool,
    pub size_bytes: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FileError {
    InvalidPath(String),
    TraversalRejected(String),
    Io(String),
}

impl fmt::Display for FileError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidPath(msg) => write!(f, "invalid path: {msg}"),
            Self::TraversalRejected(msg) => write!(f, "path traversal rejected: {msg}"),
            Self::Io(msg) => write!(f, "filesystem error: {msg}"),
        }
    }
}

impl std::error::Error for FileError {}

/// Resolves the current user's home directory from environment variables.
pub fn resolve_user_home() -> PathBuf {
    for var in ["HOME", "USERPROFILE"] {
        if let Ok(val) = std::env::var(var) {
            let trimmed = val.trim();
            if !trimmed.is_empty() {
                return PathBuf::from(trimmed);
            }
        }
    }
    PathBuf::from(".")
}

/// Validates that `subpath` stays strictly inside `managed_root` without
/// traversal (`..`), drive prefixes, NUL bytes, or symlink escapes.
pub fn validate_managed_subpath(managed_root: &Path, subpath: &str) -> Result<PathBuf, FileError> {
    if subpath.is_empty()
        || subpath.contains('\0')
        || subpath.contains('\\')
        || subpath.starts_with('/')
    {
        return Err(FileError::InvalidPath(
            "subpath must be a non-empty relative path".to_string(),
        ));
    }
    let rel = Path::new(subpath);
    for comp in rel.components() {
        if !matches!(comp, Component::Normal(_)) {
            return Err(FileError::TraversalRejected(format!(
                "forbidden component in '{subpath}'"
            )));
        }
    }

    let root_canon = fs::canonicalize(managed_root).map_err(|e| FileError::Io(e.to_string()))?;
    let candidate = root_canon.join(rel);
    if candidate.exists() {
        let cand_canon = fs::canonicalize(&candidate).map_err(|e| FileError::Io(e.to_string()))?;
        if !cand_canon.starts_with(&root_canon) {
            return Err(FileError::TraversalRejected(format!(
                "symlink escape outside '{}'",
                root_canon.display()
            )));
        }
        return Ok(cand_canon);
    }

    // If leaf does not exist yet, verify every existing ancestor stays inside root_canon.
    let mut cur = candidate.as_path();
    while let Some(parent) = cur.parent() {
        if parent.exists() {
            let p_canon = fs::canonicalize(parent).map_err(|e| FileError::Io(e.to_string()))?;
            if !p_canon.starts_with(&root_canon) {
                return Err(FileError::TraversalRejected(format!(
                    "parent symlink escape outside '{}'",
                    root_canon.display()
                )));
            }
            break;
        }
        cur = parent;
    }

    Ok(candidate)
}

/// Lists ordinary directory entries (directories first, then files, sorted by name).
pub fn list_directory(dir: &Path) -> Result<Vec<DirEntryInfo>, FileError> {
    let rd = fs::read_dir(dir).map_err(|e| FileError::Io(e.to_string()))?;
    let mut entries = Vec::new();

    for item in rd.flatten() {
        let name = item.file_name().to_string_lossy().into_owned();
        let path = item.path();
        let meta = match fs::metadata(&path) {
            Ok(m) => m,
            Err(_) => continue,
        };
        entries.push(DirEntryInfo {
            name,
            path,
            is_dir: meta.is_dir(),
            size_bytes: if meta.is_dir() { 0 } else { meta.len() },
        });
    }

    entries.sort_by(|a, b| {
        b.is_dir
            .cmp(&a.is_dir)
            .then_with(|| a.name.to_lowercase().cmp(&b.name.to_lowercase()))
    });
    Ok(entries)
}

fn validate_entry_name(name: &str) -> Result<(), FileError> {
    if name.is_empty()
        || name == "."
        || name == ".."
        || name.contains('/')
        || name.contains('\\')
        || name.contains('\0')
    {
        return Err(FileError::InvalidPath(format!("invalid entry name '{name}'")));
    }
    Ok(())
}

fn reject_emmc_path(path: &Path) -> Result<(), FileError> {
    let s = path.to_string_lossy();
    if s.contains("mmcblk0") {
        return Err(FileError::TraversalRejected(
            "internal eMMC paths are strictly forbidden".to_string(),
        ));
    }
    Ok(())
}

/// Safely creates a directory inside `parent_dir` (validating leaf name and root boundary).
pub fn create_directory(managed_root: &Path, parent_rel: &str, name: &str) -> Result<PathBuf, FileError> {
    validate_entry_name(name)?;
    let parent = if parent_rel.is_empty() {
        fs::canonicalize(managed_root).map_err(|e| FileError::Io(e.to_string()))?
    } else {
        validate_managed_subpath(managed_root, parent_rel)?
    };
    let target = parent.join(name);
    reject_emmc_path(&target)?;
    fs::create_dir(&target).map_err(|e| FileError::Io(e.to_string()))?;
    Ok(target)
}

/// Safely renames an entry within the same managed directory.
pub fn rename_entry(managed_root: &Path, rel_path: &str, new_name: &str) -> Result<PathBuf, FileError> {
    validate_entry_name(new_name)?;
    let src = validate_managed_subpath(managed_root, rel_path)?;
    reject_emmc_path(&src)?;
    let parent = src
        .parent()
        .ok_or_else(|| FileError::InvalidPath("missing parent directory".to_string()))?;
    let dst = parent.join(new_name);
    reject_emmc_path(&dst)?;
    if dst.exists() {
        return Err(FileError::Io(format!("destination already exists: {new_name}")));
    }
    fs::rename(&src, &dst).map_err(|e| FileError::Io(e.to_string()))?;
    Ok(dst)
}

/// Safely copies a regular file inside `managed_root`.
pub fn copy_file_managed(managed_root: &Path, src_rel: &str, dst_rel: &str) -> Result<u64, FileError> {
    let src = validate_managed_subpath(managed_root, src_rel)?;
    let dst = validate_managed_subpath(managed_root, dst_rel)?;
    reject_emmc_path(&src)?;
    reject_emmc_path(&dst)?;
    if !src.is_file() {
        return Err(FileError::InvalidPath("source is not a regular file".to_string()));
    }
    // Never truncate an existing file or follow a pre-existing destination symlink.
    let mut input = fs::File::open(&src).map_err(|e| FileError::Io(e.to_string()))?;
    let mut output = fs::OpenOptions::new().write(true).create_new(true).open(&dst)
        .map_err(|e| FileError::Io(e.to_string()))?;
    match std::io::copy(&mut input, &mut output) {
        Ok(bytes) => Ok(bytes),
        Err(err) => {
            drop(output);
            let _ = fs::remove_file(&dst);
            Err(FileError::Io(err.to_string()))
        }
    }
}

/// Safely moves a file or directory inside `managed_root`.
pub fn move_entry_managed(managed_root: &Path, src_rel: &str, dst_rel: &str) -> Result<PathBuf, FileError> {
    let src = validate_managed_subpath(managed_root, src_rel)?;
    let dst = validate_managed_subpath(managed_root, dst_rel)?;
    reject_emmc_path(&src)?;
    reject_emmc_path(&dst)?;
    if dst.exists() {
        return Err(FileError::Io("destination already exists".to_string()));
    }
    fs::rename(&src, &dst).map_err(|e| FileError::Io(e.to_string()))?;
    Ok(dst)
}

/// Exact entry identity used by the two-tap destructive-action confirmation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DeleteIdentity {
    path: PathBuf,
    modified: Option<std::time::SystemTime>,
    bytes: u64,
    #[cfg(unix)]
    device: u64,
    #[cfg(unix)]
    inode: u64,
}

pub fn delete_identity(root: &Path, name: &str) -> Result<DeleteIdentity, FileError> {
    validate_entry_name(name)?;
    let raw = root.join(name);
    let meta = fs::symlink_metadata(&raw).map_err(|e| FileError::Io(e.to_string()))?;
    if meta.file_type().is_symlink() {
        return Err(FileError::TraversalRejected("refusing symlink deletion".into()));
    }
    let path = validate_managed_subpath(root, name)?;
    reject_emmc_path(&path)?;
    #[cfg(unix)]
    use std::os::unix::fs::MetadataExt;
    Ok(DeleteIdentity {
        path, modified: meta.modified().ok(), bytes: meta.len(),
        #[cfg(unix)] device: meta.dev(),
        #[cfg(unix)] inode: meta.ino(),
    })
}

/// Fixed-argv opener for known document/image formats. No execution of the
/// selected file, shell interpolation, or arbitrary external handler.
pub fn open_file_command(root: &Path, name: &str) -> Result<std::process::Command, FileError> {
    validate_entry_name(name)?;
    let raw = root.join(name);
    let meta = fs::symlink_metadata(&raw).map_err(|e| FileError::Io(e.to_string()))?;
    if !meta.is_file() || meta.file_type().is_symlink() {
        return Err(FileError::InvalidPath("select a regular non-symlink file".into()));
    }
    let path = validate_managed_subpath(root, name)?;
    reject_emmc_path(&path)?;
    let ext = path.extension().and_then(|v| v.to_str()).unwrap_or_default().to_ascii_lowercase();
    let mut cmd = match ext.as_str() {
        "png" | "jpg" | "jpeg" | "webp" | "gif" | "svg" => std::process::Command::new("imv-wayland"),
        "pdf" => std::process::Command::new("zathura"),
        "html" | "htm" => std::process::Command::new("netsurf-gtk"),
        "txt" | "md" | "log" | "rs" | "toml" | "json" | "yaml" | "yml" | "sh" | "conf" | "csv" => {
            let mut c = std::process::Command::new("foot");
            c.arg("nano");
            c
        }
        _ => return Err(FileError::InvalidPath("No supported viewer for this file type".into())),
    };
    cmd.arg(path);
    Ok(cmd)
}

/// Safely deletes a file or empty directory inside `managed_root` (requires explicit `confirmed`).
pub fn delete_entry_managed(managed_root: &Path, rel_path: &str, confirmed: bool) -> Result<(), FileError> {
    if !confirmed {
        return Err(FileError::InvalidPath("deletion requires explicit confirmation".to_string()));
    }
    let target = validate_managed_subpath(managed_root, rel_path)?;
    reject_emmc_path(&target)?;
    let root_canon = fs::canonicalize(managed_root).map_err(|e| FileError::Io(e.to_string()))?;
    if target == root_canon {
        return Err(FileError::TraversalRejected("refusing to delete managed root".to_string()));
    }
    if target.is_dir() {
        fs::remove_dir(&target).map_err(|e| FileError::Io(e.to_string()))
    } else {
        fs::remove_file(&target).map_err(|e| FileError::Io(e.to_string()))
    }
}

#[cfg(test)]
mod crud_tests {
    use super::*;

    #[test]
    fn managed_crud_lifecycle_and_safety() {
        let base = std::env::temp_dir().join(format!("cyberdeck-files-crud-{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(&base).unwrap();

        let dir = create_directory(&base, "", "notes").unwrap();
        assert!(dir.is_dir());
        assert!(create_directory(&base, "", "../escape").is_err());

        let f = dir.join("a.txt");
        fs::write(&f, b"hello").unwrap();
        let renamed = rename_entry(&base, "notes/a.txt", "b.txt").unwrap();
        assert!(renamed.is_file());

        let copied = copy_file_managed(&base, "notes/b.txt", "notes/c.txt").unwrap();
        assert_eq!(copied, 5);
        fs::write(dir.join("c.txt"), b"preserve me").unwrap();
        assert!(copy_file_managed(&base, "notes/b.txt", "notes/c.txt").is_err());
        assert_eq!(fs::read(dir.join("c.txt")).unwrap(), b"preserve me");
        let other = create_directory(&base, "", "other").unwrap();
        fs::write(other.join("b.txt"), b"hello").unwrap();
        assert_ne!(delete_identity(&dir, "b.txt").unwrap(), delete_identity(&other, "b.txt").unwrap());
        let command = open_file_command(&dir, "b.txt").unwrap();
        assert_eq!(command.get_program(), "foot");
        let args: Vec<_> = command.get_args().collect();
        assert_eq!(args[0], "nano");
        assert_eq!(args[1], dir.join("b.txt").canonicalize().unwrap().as_os_str());
        fs::write(dir.join("refuse.bin"), b"not executable").unwrap();
        assert!(open_file_command(&dir, "refuse.bin").is_err());
        fs::remove_file(dir.join("refuse.bin")).unwrap();

        let moved = move_entry_managed(&base, "notes/c.txt", "notes/d.txt").unwrap();
        assert!(moved.is_file());

        assert!(delete_entry_managed(&base, "notes/d.txt", false).is_err());
        delete_entry_managed(&base, "notes/d.txt", true).unwrap();
        delete_entry_managed(&base, "notes/b.txt", true).unwrap();
        delete_entry_managed(&base, "notes", true).unwrap();
        assert!(!dir.exists());

        let _ = fs::remove_dir_all(&base);
    }
}

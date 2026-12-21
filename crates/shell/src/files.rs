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

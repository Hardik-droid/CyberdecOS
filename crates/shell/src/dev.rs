//! Phase 08B Developer Workstation module.
//!
//! Discovers installed native toolchains and user-configured project directories
//! (including paths with spaces), and builds fixed-argv editor/terminal specs.

use std::fmt;
use std::fs;
use std::path::{Component, Path, PathBuf};

pub const MAX_BUILD_LOG_BYTES: usize = 65_536;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DevToolInfo {
    pub id: &'static str,
    pub name: &'static str,
    pub binary_path: &'static str,
    pub available: bool,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ProjectEntry {
    pub name: String,
    pub path: PathBuf,
    pub project_kind: &'static str,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DevError {
    InvalidPath(String),
    Io(String),
}

impl fmt::Display for DevError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidPath(msg) => write!(f, "invalid project path: {msg}"),
            Self::Io(msg) => write!(f, "filesystem error: {msg}"),
        }
    }
}

impl std::error::Error for DevError {}

pub fn probe_dev_tools() -> Vec<DevToolInfo> {
    let specs = [
        ("rustc", "Rust (rustc)", "/usr/bin/rustc"),
        ("cargo", "Cargo", "/usr/bin/cargo"),
        ("go", "Go", "/usr/bin/go"),
        ("gcc", "GCC", "/usr/bin/gcc"),
        ("g++", "G++", "/usr/bin/g++"),
        ("make", "Make", "/usr/bin/make"),
        ("python3", "Python 3", "/usr/bin/python3"),
        ("git", "Git", "/usr/bin/git"),
        ("nvim", "Neovim", "/usr/bin/nvim"),
        ("pkgconf", "pkgconf", "/usr/bin/pkgconf"),
    ];
    specs
        .into_iter()
        .map(|(id, name, binary_path)| DevToolInfo {
            id,
            name,
            binary_path,
            available: Path::new(binary_path).is_file(),
        })
        .collect()
}

/// Lists project subdirectories under `projects_root` safely (supports spaces in names).
pub fn list_projects(projects_root: &Path) -> Result<Vec<ProjectEntry>, DevError> {
    if !projects_root.is_dir() {
        return Ok(Vec::new());
    }
    let root_canon = fs::canonicalize(projects_root).map_err(|e| DevError::Io(e.to_string()))?;
    let rd = fs::read_dir(&root_canon).map_err(|e| DevError::Io(e.to_string()))?;
    let mut projects = Vec::new();

    for entry in rd.flatten() {
        let path = entry.path();
        let Ok(canon) = fs::canonicalize(&path) else {
            continue;
        };
        if !canon.starts_with(&root_canon) || !canon.is_dir() {
            continue;
        }
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.starts_with('.') {
            continue;
        }
        let project_kind = detect_project_kind(&canon);
        projects.push(ProjectEntry {
            name,
            path: canon,
            project_kind,
        });
    }

    projects.sort_by_key(|a| a.name.to_lowercase());
    Ok(projects)
}

fn detect_project_kind(dir: &Path) -> &'static str {
    if dir.join("Cargo.toml").is_file() {
        "Rust"
    } else if dir.join("go.mod").is_file() {
        "Go"
    } else if dir.join("Makefile").is_file() || dir.join("CMakeLists.txt").is_file() {
        "C/C++"
    } else if dir.join("pyproject.toml").is_file() || dir.join("main.py").is_file() {
        "Python"
    } else {
        "Folder"
    }
}

/// Validates a project subdirectory name inside `projects_root` (allows spaces, blocks traversal).
pub fn validate_project_dir(projects_root: &Path, name: &str) -> Result<PathBuf, DevError> {
    if name.is_empty() || name.contains('\0') || name.contains('\\') || name.starts_with('/') {
        return Err(DevError::InvalidPath(
            "project name must be relative".to_string(),
        ));
    }
    for comp in Path::new(name).components() {
        if !matches!(comp, Component::Normal(_)) {
            return Err(DevError::InvalidPath(
                "forbidden traversal component".to_string(),
            ));
        }
    }
    let root_canon = fs::canonicalize(projects_root).map_err(|e| DevError::Io(e.to_string()))?;
    let target =
        fs::canonicalize(root_canon.join(name)).map_err(|e| DevError::Io(e.to_string()))?;
    if !target.starts_with(&root_canon) || !target.is_dir() {
        return Err(DevError::InvalidPath(
            "project escapes projects_root or is not a directory".to_string(),
        ));
    }
    Ok(target)
}

/// Builds fixed arguments for opening `nvim` inside `foot` (handles spaces in paths).
pub fn build_editor_terminal_argv(nvim_bin: &str) -> Vec<String> {
    vec![
        "--title".to_string(),
        "CyberDeck Dev".to_string(),
        nvim_bin.to_string(),
    ]
}

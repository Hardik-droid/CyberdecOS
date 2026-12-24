//! Phase 07 Gaming module: legal user-supplied library index, trusted
//! RetroArch/libretro launcher, input device inspection, and optional
//! Moonlight/Sunshine streaming contract.
//!
//! Does NOT bundle or distribute ROMs, BIOS files, or default streaming hosts.

use std::collections::HashSet;
use std::fmt;
use std::fs::{self, OpenOptions};
use std::io::Write;
use std::path::{Component, Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::Instant;

pub const LIBRARY_SCHEMA_VERSION: u32 = 1;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum GameFilter {
    All,
    Favorites,
    Recent,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EntryStatus {
    Ready,
    Missing,
    UnsupportedExtension,
    CoreUnavailable,
}

impl EntryStatus {
    pub fn label(self) -> &'static str {
        match self {
            Self::Ready => "Available",
            Self::Missing => "MISSING",
            Self::UnsupportedExtension => "UNSUPPORTED",
            Self::CoreUnavailable => "CORE N/A",
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct CoreSpec {
    pub id: &'static str,
    pub display_name: &'static str,
    pub so_filename: &'static str,
    pub extensions: &'static [&'static str],
}

pub const TRUSTED_CORES: &[CoreSpec] = &[
    CoreSpec {
        id: "libretro-gambatte",
        display_name: "Game Boy / Color (Gambatte)",
        so_filename: "gambatte_libretro.so",
        extensions: &["gb", "gbc"],
    },
    CoreSpec {
        id: "libretro-nestopia",
        display_name: "NES (Nestopia)",
        so_filename: "nestopia_libretro.so",
        extensions: &["nes"],
    },
    CoreSpec {
        id: "libretro-snes9x",
        display_name: "SNES (Snes9x)",
        so_filename: "snes9x_libretro.so",
        extensions: &["sfc", "smc"],
    },
    CoreSpec {
        id: "libretro-mgba",
        display_name: "GBA (mGBA)",
        so_filename: "mgba_libretro.so",
        extensions: &["gba"],
    },
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GameEntry {
    pub id: String,
    pub title: String,
    pub relative_path: String,
    pub core_id: String,
    pub favorite: bool,
    pub last_played_unix_ms: Option<u64>,
    pub cover_art_relative_path: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct GameLibrary {
    pub schema_version: u32,
    pub library_root: String,
    pub saves_dir: String,
    pub entries: Vec<GameEntry>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ResolvedGameEntry {
    pub entry: GameEntry,
    pub status: EntryStatus,
    pub detail: String,
    pub rom_path: Option<PathBuf>,
    pub core_so_path: Option<PathBuf>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StreamingProfile {
    pub id: &'static str,
    pub label: &'static str,
    pub width: u32,
    pub height: u32,
    pub target_fps: u32,
    pub validated: bool,
}

pub const STREAMING_PROFILES: &[StreamingProfile] = &[
    StreamingProfile {
        id: "low_480p",
        label: "854x480 @ 30fps (Unvalidated)",
        width: 854,
        height: 480,
        target_fps: 30,
        validated: false,
    },
    StreamingProfile {
        id: "med_720p",
        label: "1280x720 @ 30fps (Unvalidated)",
        width: 1280,
        height: 720,
        target_fps: 30,
        validated: false,
    },
    StreamingProfile {
        id: "high_1080p",
        label: "1920x1080 @ 60fps (Unvalidated)",
        width: 1920,
        height: 1080,
        target_fps: 60,
        validated: false,
    },
];

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct MoonlightStatus {
    pub installed: bool,
    pub binary_path: Option<PathBuf>,
    pub detail: String,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SessionOutcome {
    pub exit_code: Option<i32>,
    pub duration_ms: u64,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum GamingError {
    Parse(String),
    Validation(String),
    PathBoundary(String),
    Launch(String),
    Io(String),
}

impl fmt::Display for GamingError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Parse(msg) => write!(f, "library parse error: {msg}"),
            Self::Validation(msg) => write!(f, "library validation error: {msg}"),
            Self::PathBoundary(msg) => write!(f, "path boundary error: {msg}"),
            Self::Launch(msg) => write!(f, "emulator launch error: {msg}"),
            Self::Io(msg) => write!(f, "library I/O error: {msg}"),
        }
    }
}

impl std::error::Error for GamingError {}

/// Default user-owned library index path (`XDG_DATA_HOME` or `HOME/.local/share`).
pub fn resolve_library_index_path() -> Option<PathBuf> {
    if let Ok(xdg) = std::env::var("XDG_DATA_HOME") {
        let trimmed = xdg.trim();
        if !trimmed.is_empty() {
            return Some(PathBuf::from(trimmed).join("cyberdeck").join("games.toml"));
        }
    }
    let home = std::env::var("HOME")
        .or_else(|_| std::env::var("USERPROFILE"))
        .ok()?;
    let trimmed = home.trim();
    if trimmed.is_empty() {
        return None;
    }
    Some(
        PathBuf::from(trimmed)
            .join(".local")
            .join("share")
            .join("cyberdeck")
            .join("games.toml"),
    )
}

/// Default empty library anchored under the user's `Games` and `saves` folders.
pub fn default_user_library() -> GameLibrary {
    let base = std::env::var("HOME")
        .or_else(|_| std::env::var("USERPROFILE"))
        .unwrap_or_else(|_| ".".to_string());
    let games_root = PathBuf::from(&base).join("Games");
    let saves_root = PathBuf::from(&base)
        .join(".local")
        .join("share")
        .join("cyberdeck")
        .join("saves");
    GameLibrary {
        schema_version: LIBRARY_SCHEMA_VERSION,
        library_root: games_root.display().to_string(),
        saves_dir: saves_root.display().to_string(),
        entries: Vec::new(),
    }
}

pub fn find_core_spec(core_id: &str) -> Option<&'static CoreSpec> {
    TRUSTED_CORES.iter().find(|c| c.id == core_id)
}

pub fn is_supported_extension_for_core(core: &CoreSpec, rel_path: &str) -> bool {
    let Some(ext) = Path::new(rel_path).extension().and_then(|e| e.to_str()) else {
        return false;
    };
    let lower = ext.to_ascii_lowercase();
    core.extensions.iter().any(|allowed| *allowed == lower)
}

/// Resolves a verified libretro `.so` path inside standard Debian 13 directories.
pub fn resolve_core_so_path(core: &CoreSpec) -> Option<PathBuf> {
    let arch_dir = match std::env::consts::ARCH {
        "x86_64" => "/usr/lib/x86_64-linux-gnu/libretro",
        "aarch64" => "/usr/lib/aarch64-linux-gnu/libretro",
        _ => "/usr/lib/libretro",
    };
    for dir in [arch_dir, "/usr/lib/libretro"] {
        let cand = Path::new(dir).join(core.so_filename);
        if cand.is_file() {
            return Some(cand);
        }
    }
    None
}

pub fn resolve_retroarch_binary() -> Option<PathBuf> {
    for p in ["/usr/bin/retroarch", "/usr/games/retroarch"] {
        let cand = Path::new(p);
        if cand.is_file() {
            return Some(cand.to_path_buf());
        }
    }
    None
}

/// Validates that `rel_path` stays strictly inside `library_root` without
/// traversal (`..`), drive prefixes, NUL bytes, or symlink escapes.
pub fn validate_rom_subpath(library_root: &Path, rel_path: &str) -> Result<PathBuf, GamingError> {
    if rel_path.is_empty()
        || rel_path.contains('\0')
        || rel_path.contains('\\')
        || rel_path.starts_with('/')
    {
        return Err(GamingError::PathBoundary(
            "entry relative_path must be a non-empty relative path".to_string(),
        ));
    }
    let rel = Path::new(rel_path);
    for comp in rel.components() {
        if !matches!(comp, Component::Normal(_)) {
            return Err(GamingError::PathBoundary(format!(
                "forbidden path component in '{rel_path}'"
            )));
        }
    }

    let root_canon = fs::canonicalize(library_root)
        .map_err(|e| GamingError::PathBoundary(format!("library_root unreadable: {e}")))?;
    let candidate = root_canon.join(rel);
    if !candidate.exists() {
        return Err(GamingError::Io("entry file missing on disk".to_string()));
    }
    let cand_canon = fs::canonicalize(&candidate)
        .map_err(|e| GamingError::PathBoundary(format!("cannot canonicalize entry: {e}")))?;
    if !cand_canon.starts_with(&root_canon) {
        return Err(GamingError::PathBoundary(format!(
            "symlink escape outside '{}'",
            root_canon.display()
        )));
    }
    if !cand_canon.is_file() {
        return Err(GamingError::Validation(
            "entry target is not a regular file".to_string(),
        ));
    }
    Ok(cand_canon)
}

/// Evaluates an entry against the user's `library_root` and installed cores.
/// Never executes the game file directly.
pub fn resolve_game_entry(library: &GameLibrary, entry: &GameEntry) -> ResolvedGameEntry {
    let Some(core) = find_core_spec(&entry.core_id) else {
        return ResolvedGameEntry {
            entry: entry.clone(),
            status: EntryStatus::CoreUnavailable,
            detail: format!("Unknown or untrusted core '{}'.", entry.core_id),
            rom_path: None,
            core_so_path: None,
        };
    };

    if !is_supported_extension_for_core(core, &entry.relative_path) {
        return ResolvedGameEntry {
            entry: entry.clone(),
            status: EntryStatus::UnsupportedExtension,
            detail: format!(
                "Unsupported file extension for {} (expected: {}).",
                core.id,
                core.extensions.join(", ")
            ),
            rom_path: None,
            core_so_path: None,
        };
    }

    let rom_path =
        match validate_rom_subpath(Path::new(&library.library_root), &entry.relative_path) {
            Ok(p) => p,
            Err(GamingError::Io(_)) => {
                return ResolvedGameEntry {
                    entry: entry.clone(),
                    status: EntryStatus::Missing,
                    detail: format!("File missing: {}", entry.relative_path),
                    rom_path: None,
                    core_so_path: None,
                };
            }
            Err(err) => {
                return ResolvedGameEntry {
                    entry: entry.clone(),
                    status: EntryStatus::Missing,
                    detail: err.to_string(),
                    rom_path: None,
                    core_so_path: None,
                };
            }
        };

    let Some(core_so) = resolve_core_so_path(core) else {
        return ResolvedGameEntry {
            entry: entry.clone(),
            status: EntryStatus::CoreUnavailable,
            detail: format!("Core '{}' ({}) not installed.", core.id, core.so_filename),
            rom_path: Some(rom_path),
            core_so_path: None,
        };
    };

    if resolve_retroarch_binary().is_none() {
        return ResolvedGameEntry {
            entry: entry.clone(),
            status: EntryStatus::CoreUnavailable,
            detail: "RetroArch binary (/usr/bin/retroarch) not installed.".to_string(),
            rom_path: Some(rom_path),
            core_so_path: Some(core_so),
        };
    }

    ResolvedGameEntry {
        entry: entry.clone(),
        status: EntryStatus::Ready,
        detail: format!("Ready with {} ({}).", core.display_name, core.so_filename),
        rom_path: Some(rom_path),
        core_so_path: Some(core_so),
    }
}

/// Filters entries for `All`, `Favorites`, or `Recent` (`last_played_unix_ms` descending).
pub fn filter_entries(entries: &[ResolvedGameEntry], filter: GameFilter) -> Vec<ResolvedGameEntry> {
    match filter {
        GameFilter::All => entries.to_vec(),
        GameFilter::Favorites => entries
            .iter()
            .filter(|e| e.entry.favorite)
            .cloned()
            .collect(),
        GameFilter::Recent => {
            let mut recent: Vec<ResolvedGameEntry> = entries
                .iter()
                .filter(|e| e.entry.last_played_unix_ms.is_some())
                .cloned()
                .collect();
            recent.sort_by(|a, b| {
                b.entry
                    .last_played_unix_ms
                    .cmp(&a.entry.last_played_unix_ms)
            });
            recent
        }
    }
}

/// Builds a fixed argument vector for RetroArch without invoking any shell.
pub fn build_retroarch_argv(
    core_so_path: &Path,
    rom_path: &Path,
) -> Result<Vec<String>, GamingError> {
    let core_s = core_so_path
        .to_str()
        .ok_or_else(|| GamingError::Launch("non-UTF-8 core path".to_string()))?;
    let rom_s = rom_path
        .to_str()
        .ok_or_else(|| GamingError::Launch("non-UTF-8 ROM path".to_string()))?;
    if core_s.is_empty() || core_s.contains('\0') || rom_s.is_empty() || rom_s.contains('\0') {
        return Err(GamingError::Launch(
            "empty or NUL-containing launch argument".to_string(),
        ));
    }
    Ok(vec![
        "-L".to_string(),
        core_s.to_string(),
        "--".to_string(),
        rom_s.to_string(),
    ])
}

/// Launches RetroArch directly with fixed arguments (non-root) and records exit code & duration.
pub fn launch_retroarch_blocking(
    retroarch_bin: &Path,
    core_so_path: &Path,
    saves_dir: &Path,
    rom_path: &Path,
) -> Result<SessionOutcome, GamingError> {
    let argv = build_retroarch_argv(core_so_path, rom_path)?;
    if let Err(err) = fs::create_dir_all(saves_dir) {
        return Err(GamingError::Io(format!(
            "cannot prepare saves_dir '{}': {err}",
            saves_dir.display()
        )));
    }
    let started = Instant::now();
    let status = Command::new(retroarch_bin)
        .args(&argv)
        .current_dir(saves_dir)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .map_err(|e| GamingError::Launch(e.to_string()))?;
    let duration_ms = started.elapsed().as_millis().min(u128::from(u64::MAX)) as u64;
    Ok(SessionOutcome {
        exit_code: status.code(),
        duration_ms,
    })
}

/// Detects real Linux input event devices without inventing virtual controllers.
pub fn detect_input_devices() -> Vec<String> {
    #[cfg(target_os = "linux")]
    {
        let mut names = Vec::new();
        if let Ok(rd) = fs::read_dir("/sys/class/input") {
            let mut paths: Vec<PathBuf> = rd.filter_map(|e| e.ok().map(|d| d.path())).collect();
            paths.sort();
            for p in paths {
                let Some(fname) = p.file_name().and_then(|s| s.to_str()) else {
                    continue;
                };
                if !fname.starts_with("event") {
                    continue;
                }
                if let Ok(name) = fs::read_to_string(p.join("device").join("name")) {
                    let trimmed = name.trim();
                    if !trimmed.is_empty() {
                        names.push(format!("{fname}: {trimmed}"));
                    }
                }
            }
        }
        names
    }

    #[cfg(not(target_os = "linux"))]
    {
        Vec::new()
    }
}

/// Probes for an installed Moonlight streaming client (`moonlight` / `moonlight-qt`).
pub fn probe_moonlight_status() -> MoonlightStatus {
    for candidate in ["/usr/bin/moonlight-qt", "/usr/bin/moonlight"] {
        let p = Path::new(candidate);
        if p.is_file() {
            return MoonlightStatus {
                installed: true,
                binary_path: Some(p.to_path_buf()),
                detail: format!("Found {candidate} (requires user-operated Sunshine host)."),
            };
        }
    }
    MoonlightStatus {
        installed: false,
        binary_path: None,
        detail: "moonlight-qt not installed (optional; requires Debian 13 package/build and user Sunshine host)."
            .to_string(),
    }
}

/// Parses and validates a versioned `games.toml` library index.
pub fn parse_and_validate_library(raw: &str) -> Result<GameLibrary, GamingError> {
    let mut schema_version: Option<u32> = None;
    let mut library_root: Option<String> = None;
    let mut saves_dir: Option<String> = None;
    let mut entries: Vec<GameEntry> = Vec::new();
    let mut current: Option<GameEntryDraft> = None;

    for raw_line in raw.lines() {
        let line = strip_comment(raw_line).trim();
        if line.is_empty() {
            continue;
        }
        if line == "[[entries]]" {
            if let Some(draft) = current.take() {
                entries.push(draft.finish()?);
            }
            current = Some(GameEntryDraft::default());
            continue;
        }
        let Some((k, v)) = line.split_once('=') else {
            return Err(GamingError::Parse("expected key = value".to_string()));
        };
        let key = k.trim();
        let val = v.trim();

        if let Some(ref mut draft) = current {
            match key {
                "id" => draft.id = Some(parse_quoted(val)?),
                "title" => draft.title = Some(parse_quoted(val)?),
                "relative_path" => draft.relative_path = Some(parse_quoted(val)?),
                "core_id" => draft.core_id = Some(parse_quoted(val)?),
                "favorite" => draft.favorite = parse_bool(val)?,
                "last_played_unix_ms" => {
                    draft.last_played_unix_ms =
                        Some(val.parse::<u64>().map_err(|_| {
                            GamingError::Parse("invalid last_played_unix_ms".into())
                        })?);
                }
                "cover_art_relative_path" => {
                    draft.cover_art_relative_path = Some(parse_quoted(val)?);
                }
                _ => {}
            }
        } else {
            match key {
                "schema_version" => {
                    schema_version = Some(
                        val.parse::<u32>()
                            .map_err(|_| GamingError::Parse("invalid schema_version".into()))?,
                    );
                }
                "library_root" => library_root = Some(parse_quoted(val)?),
                "saves_dir" => saves_dir = Some(parse_quoted(val)?),
                _ => {}
            }
        }
    }

    if let Some(draft) = current.take() {
        entries.push(draft.finish()?);
    }

    if schema_version != Some(LIBRARY_SCHEMA_VERSION) {
        return Err(GamingError::Validation(
            "schema_version must be 1".to_string(),
        ));
    }
    let library_root =
        library_root.ok_or_else(|| GamingError::Validation("missing library_root".into()))?;
    let saves_dir = saves_dir.ok_or_else(|| GamingError::Validation("missing saves_dir".into()))?;
    if library_root.trim().is_empty() || saves_dir.trim().is_empty() {
        return Err(GamingError::Validation(
            "library_root and saves_dir must be non-empty".to_string(),
        ));
    }

    let mut seen_ids = HashSet::new();
    for entry in &entries {
        if !seen_ids.insert(entry.id.clone()) {
            return Err(GamingError::Validation(format!(
                "duplicate entry id '{}'",
                entry.id
            )));
        }
    }

    Ok(GameLibrary {
        schema_version: LIBRARY_SCHEMA_VERSION,
        library_root,
        saves_dir,
        entries,
    })
}

pub fn load_library(path: &Path) -> Result<GameLibrary, GamingError> {
    match fs::read_to_string(path) {
        Ok(raw) => parse_and_validate_library(&raw),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => Ok(default_user_library()),
        Err(err) => Err(GamingError::Io(err.to_string())),
    }
}

pub fn atomic_save_library(path: &Path, lib: &GameLibrary) -> Result<(), GamingError> {
    if lib.schema_version != LIBRARY_SCHEMA_VERSION {
        return Err(GamingError::Validation("invalid schema_version".into()));
    }
    let mut seen = HashSet::new();
    for e in &lib.entries {
        if e.id.is_empty() || !seen.insert(&e.id) {
            return Err(GamingError::Validation(
                "invalid or duplicate entry id".into(),
            ));
        }
    }

    let mut out = format!(
        "# CyberDeck OS user game library (schema_version = 1)\n\
         schema_version = 1\n\
         library_root = \"{}\"\n\
         saves_dir = \"{}\"\n",
        escape_toml(&lib.library_root),
        escape_toml(&lib.saves_dir)
    );
    for e in &lib.entries {
        out.push_str("\n[[entries]]\n");
        out.push_str(&format!("id = \"{}\"\n", escape_toml(&e.id)));
        out.push_str(&format!("title = \"{}\"\n", escape_toml(&e.title)));
        out.push_str(&format!(
            "relative_path = \"{}\"\n",
            escape_toml(&e.relative_path)
        ));
        out.push_str(&format!("core_id = \"{}\"\n", escape_toml(&e.core_id)));
        out.push_str(&format!("favorite = {}\n", e.favorite));
        if let Some(ts) = e.last_played_unix_ms {
            out.push_str(&format!("last_played_unix_ms = {ts}\n"));
        }
        if let Some(ref art) = e.cover_art_relative_path {
            out.push_str(&format!(
                "cover_art_relative_path = \"{}\"\n",
                escape_toml(art)
            ));
        }
    }

    let parent = path
        .parent()
        .ok_or_else(|| GamingError::Io("library path has no parent".into()))?;
    fs::create_dir_all(parent).map_err(|e| GamingError::Io(e.to_string()))?;
    let fname = path
        .file_name()
        .and_then(|s| s.to_str())
        .ok_or_else(|| GamingError::Io("invalid library filename".into()))?;
    let tmp = parent.join(format!(".{fname}.tmp.{}", std::process::id()));

    let write_res = (|| -> Result<(), std::io::Error> {
        let mut opts = OpenOptions::new();
        opts.write(true).create(true).truncate(true);
        #[cfg(unix)]
        {
            use std::os::unix::fs::OpenOptionsExt;
            opts.mode(0o600);
        }
        let mut f = opts.open(&tmp)?;
        f.write_all(out.as_bytes())?;
        f.sync_all()?;
        Ok(())
    })();
    if let Err(err) = write_res {
        let _ = fs::remove_file(&tmp);
        return Err(GamingError::Io(err.to_string()));
    }
    if let Err(err) = fs::rename(&tmp, path) {
        let _ = fs::remove_file(&tmp);
        return Err(GamingError::Io(err.to_string()));
    }
    Ok(())
}

#[derive(Default)]
struct GameEntryDraft {
    id: Option<String>,
    title: Option<String>,
    relative_path: Option<String>,
    core_id: Option<String>,
    favorite: bool,
    last_played_unix_ms: Option<u64>,
    cover_art_relative_path: Option<String>,
}

impl GameEntryDraft {
    fn finish(self) -> Result<GameEntry, GamingError> {
        let id = self
            .id
            .ok_or_else(|| GamingError::Validation("entry missing id".into()))?;
        if id.is_empty()
            || !id
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-' || b == b'_')
        {
            return Err(GamingError::Validation(format!("invalid entry id '{id}'")));
        }
        let title = self
            .title
            .ok_or_else(|| GamingError::Validation("entry missing title".into()))?;
        let relative_path = self
            .relative_path
            .ok_or_else(|| GamingError::Validation("entry missing relative_path".into()))?;
        let core_id = self
            .core_id
            .ok_or_else(|| GamingError::Validation("entry missing core_id".into()))?;
        Ok(GameEntry {
            id,
            title,
            relative_path,
            core_id,
            favorite: self.favorite,
            last_played_unix_ms: self.last_played_unix_ms,
            cover_art_relative_path: self.cover_art_relative_path,
        })
    }
}

fn strip_comment(line: &str) -> &str {
    let mut in_quotes = false;
    let mut escape = false;
    for (idx, ch) in line.char_indices() {
        if escape {
            escape = false;
            continue;
        }
        if ch == '\\' && in_quotes {
            escape = true;
            continue;
        }
        if ch == '"' {
            in_quotes = !in_quotes;
            continue;
        }
        if ch == '#' && !in_quotes {
            return &line[..idx];
        }
    }
    line
}

fn parse_bool(val: &str) -> Result<bool, GamingError> {
    match val {
        "true" => Ok(true),
        "false" => Ok(false),
        _ => Err(GamingError::Parse(format!("invalid boolean '{val}'"))),
    }
}

fn parse_quoted(val: &str) -> Result<String, GamingError> {
    if val.len() >= 2 && val.starts_with('"') && val.ends_with('"') {
        Ok(val[1..val.len() - 1].replace("\\\"", "\""))
    } else {
        Err(GamingError::Parse(format!("expected quoted string: {val}")))
    }
}

fn escape_toml(raw: &str) -> String {
    raw.replace('\\', "\\\\").replace('"', "\\\"")
}

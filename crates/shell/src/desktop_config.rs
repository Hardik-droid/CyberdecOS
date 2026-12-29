//! Phase 15 desktop appearance persistence, MIME/extension app associations
//! ("Open With"), bounded recent files, and favorite applications.
//! Pure safe Rust (`#![forbid(unsafe_code)]`).

use std::collections::VecDeque;
use std::fs;
use std::path::Path;

pub const MAX_RECENT_FILES: usize = 20;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DesktopConfig {
    pub layout: String,       // "desktop" | "dock" | "tablet"
    pub theme: String,        // "dark" | "light" | "auto"
    pub accent: String,       // "blue" | "teal" | "indigo" | "emerald"
    pub wallpaper: String,    // "ocean" | "cobalt" | "slate" | "aurora"
    pub taskbar_pos: String,  // "bottom" | "top"
    pub icon_size: u16,       // 20 | 24 | 28
    pub scale_pct: u16,       // 100 | 125 | 150
    pub favorites: Vec<String>,
    pub recent_files: VecDeque<String>,
}

impl Default for DesktopConfig {
    fn default() -> Self {
        Self {
            layout: "desktop".to_owned(),
            theme: "dark".to_owned(),
            accent: "blue".to_owned(),
            wallpaper: "ocean".to_owned(),
            taskbar_pos: "bottom".to_owned(),
            icon_size: 24,
            scale_pct: 100,
            favorites: vec![
                "files".to_owned(),
                "terminal".to_owned(),
                "browser".to_owned(),
                "editor".to_owned(),
                "settings".to_owned(),
            ],
            recent_files: VecDeque::new(),
        }
    }
}

impl DesktopConfig {
    pub fn record_recent_file(&mut self, path: &str) {
        let p = path.trim();
        if p.is_empty() {
            return;
        }
        self.recent_files.retain(|x| x != p);
        self.recent_files.push_front(p.to_owned());
        while self.recent_files.len() > MAX_RECENT_FILES {
            self.recent_files.pop_back();
        }
    }

    pub fn toggle_favorite(&mut self, app_id: &str) -> bool {
        if let Some(pos) = self.favorites.iter().position(|f| f == app_id) {
            self.favorites.remove(pos);
            false
        } else {
            self.favorites.push(app_id.to_owned());
            true
        }
    }

    pub fn resolve_auto_dark(hour_0_to_23: u8) -> bool {
        !(7..19).contains(&hour_0_to_23)
    }

    pub fn to_kv(&self) -> String {
        let favs = self.favorites.join(",");
        let rec = self.recent_files.iter().cloned().collect::<Vec<_>>().join("|");
        format!(
            "layout={}\ntheme={}\naccent={}\nwallpaper={}\ntaskbar_pos={}\nicon_size={}\nscale_pct={}\nfavorites={}\nrecent_files={}\n",
            self.layout, self.theme, self.accent, self.wallpaper,
            self.taskbar_pos, self.icon_size, self.scale_pct, favs, rec
        )
    }

    pub fn from_kv(raw: &str) -> Self {
        let mut cfg = Self::default();
        for line in raw.lines() {
            let Some((k, v)) = line.trim().split_once('=') else { continue };
            match k {
                "layout" if matches!(v, "desktop" | "dock" | "tablet") => cfg.layout = v.to_owned(),
                "theme" if matches!(v, "dark" | "light" | "auto") => cfg.theme = v.to_owned(),
                "accent" if matches!(v, "blue" | "teal" | "indigo" | "emerald") => cfg.accent = v.to_owned(),
                "wallpaper" if matches!(v, "ocean" | "cobalt" | "slate" | "aurora") => cfg.wallpaper = v.to_owned(),
                "taskbar_pos" if matches!(v, "bottom" | "top") => cfg.taskbar_pos = v.to_owned(),
                "icon_size" => {
                    if let Ok(n) = v.parse::<u16>() {
                        if matches!(n, 20 | 24 | 28) { cfg.icon_size = n; }
                    }
                }
                "scale_pct" => {
                    if let Ok(n) = v.parse::<u16>() {
                        if matches!(n, 100 | 125 | 150) { cfg.scale_pct = n; }
                    }
                }
                "favorites" if !v.is_empty() => {
                    cfg.favorites = v.split(',').filter(|s| !s.is_empty()).map(str::to_owned).collect();
                }
                "recent_files" if !v.is_empty() => {
                    cfg.recent_files = v.split('|').filter(|s| !s.is_empty()).take(MAX_RECENT_FILES).map(str::to_owned).collect();
                }
                _ => {}
            }
        }
        cfg
    }

    pub fn save_atomic(&self, path: &Path) -> Result<(), std::io::Error> {
        if let Some(parent) = path.parent() {
            fs::create_dir_all(parent)?;
        }
        let tmp = path.with_extension("tmp");
        fs::write(&tmp, self.to_kv())?;
        fs::rename(tmp, path)
    }
}

/// Open-With application associations by file extension.
pub fn open_with_candidates(path: &Path) -> Vec<(&'static str, &'static str)> {
    let ext = path
        .extension()
        .and_then(|e| e.to_str())
        .map(|s| s.to_ascii_lowercase())
        .unwrap_or_default();
    match ext.as_str() {
        "png" | "jpg" | "jpeg" | "webp" | "gif" | "svg" => vec![("imv-wayland", "Image Viewer")],
        "pdf" => vec![("zathura", "PDF Viewer")],
        "html" | "htm" => vec![("netsurf-gtk", "NetSurf Browser"), ("nano", "Text Editor")],
        "txt" | "md" | "log" | "rs" | "toml" | "json" | "yaml" | "yml" | "sh" | "conf" => {
            vec![("nano", "Text Editor"), ("foot", "Terminal")]
        }
        _ => vec![("nano", "Text Editor"), ("foot", "Terminal")],
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn roundtrip_auto_theme_recent_and_associations() {
        let mut cfg = DesktopConfig::default();
        cfg.theme = "auto".to_owned();
        cfg.wallpaper = "aurora".to_owned();
        cfg.taskbar_pos = "top".to_owned();
        cfg.record_recent_file("/home/cyber/notes.txt");
        for i in 0..25 {
            cfg.record_recent_file(&format!("/home/cyber/f{i}.md"));
        }
        assert_eq!(cfg.recent_files.len(), MAX_RECENT_FILES);
        let parsed = DesktopConfig::from_kv(&cfg.to_kv());
        assert_eq!(parsed.theme, "auto");
        assert_eq!(parsed.wallpaper, "aurora");
        assert_eq!(parsed.taskbar_pos, "top");
        assert_eq!(parsed.recent_files.len(), MAX_RECENT_FILES);
        assert!(!DesktopConfig::resolve_auto_dark(12));
        assert!(DesktopConfig::resolve_auto_dark(22));
        assert_eq!(open_with_candidates(Path::new("doc.pdf"))[0].0, "zathura");
        assert_eq!(open_with_candidates(Path::new("pic.png"))[0].0, "imv-wayland");
        assert_eq!(open_with_candidates(Path::new("page.html"))[0].0, "netsurf-gtk");
    }
}

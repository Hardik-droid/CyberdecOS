//! Safe bounded preferences for decorative screens. No passwords or security state.
use std::{fs, io::{self, Read, Write}, path::{Path,PathBuf}};

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Personalization {
    pub wallpaper: u8, pub clock: u8, pub widgets: bool, pub compact: bool, pub motion: bool,
}
impl Default for Personalization {
    fn default() -> Self { Self { wallpaper:0, clock:0, widgets:false, compact:false, motion:false } }
}
impl Personalization {
    pub fn change(&mut self, action:&str) -> bool {
        match action {
            "wallpaper" => self.wallpaper=(self.wallpaper+1)%4,
            "clock" => self.clock=(self.clock+1)%3,
            "widgets" => self.widgets=!self.widgets,
            "compact" => self.compact=!self.compact,
            "motion" => self.motion=!self.motion,
            "reset" => *self=Self::default(),
            _ => return false,
        }; true
    }
    pub fn encode(&self) -> String {
        format!("1 {} {} {} {} {}\n",self.wallpaper,self.clock,u8::from(self.widgets),u8::from(self.compact),u8::from(self.motion))
    }
    pub fn decode(s:&str) -> Option<Self> {
        let v=s.split_whitespace().map(str::parse::<u8>).collect::<Result<Vec<_>,_>>().ok()?;
        if v.len()!=6 || v[0]!=1 || v[1]>3 || v[2]>2 || v[3..].iter().any(|&n|n>1) {return None;}
        Some(Self { wallpaper:v[1],clock:v[2],widgets:v[3]==1,compact:v[4]==1,motion:v[5]==1 })
    }
}
// User runtime directory only. The target's storage rollback is never bypassed.
pub fn session_path() -> Option<PathBuf> {
    let dir=PathBuf::from(std::env::var_os("XDG_RUNTIME_DIR")?).canonicalize().ok()?;
    if !dir.starts_with("/run/user") || dir == Path::new("/run/user") || !dir.is_dir() {return None;}
    // Confirm runtime directory lives on a volatile mount. Fail closed otherwise.
    let mounts=fs::read_to_string("/proc/self/mountinfo").ok()?;
    let mut best:Option<(usize,&str)>=None;
    for line in mounts.lines() {
        let Some((left,right))=line.split_once(" - ") else {continue};
        let Some(mount)=left.split_whitespace().nth(4) else {continue};
        let Some(kind)=right.split_whitespace().next() else {continue};
        if dir.starts_with(Path::new(mount)) && best.is_none_or(|(n,_)|mount.len()>=n) {best=Some((mount.len(),kind));}
    }
    if !best.is_some_and(|(_,kind)|kind=="tmpfs"||kind=="ramfs") {return None;}
    Some(dir.join("cyberspace-personalization-v1"))
}
pub fn load(path:&Path)->Option<Personalization>{
    let meta=fs::symlink_metadata(path).ok()?;
    if !meta.is_file()||meta.len()>128 {return None;}
    let mut text=String::new();
    fs::File::open(path).ok()?.take(128).read_to_string(&mut text).ok()?;
    Personalization::decode(&text)
}
pub fn save(path:&Path,prefs:Personalization)->io::Result<()> {
    let tmp=path.with_extension(format!("tmp-{}",std::process::id()));
    let mut opts=fs::OpenOptions::new(); opts.write(true).create_new(true);
    #[cfg(unix)] {use std::os::unix::fs::OpenOptionsExt;opts.mode(0o600);}
    let mut file=opts.open(&tmp)?;
    let result=(||{file.write_all(prefs.encode().as_bytes())?;file.sync_all()?;fs::rename(&tmp,path)})();
    if result.is_err(){let _=fs::remove_file(tmp);}
    result
}
#[cfg(test)] mod tests {
 use super::*;
 #[test] fn cycles_and_roundtrips(){let mut p=Personalization::default(); for _ in 0..4{p.change("wallpaper");} for _ in 0..3{p.change("clock");}assert_eq!(p,Personalization::default());p.change("motion");p.change("widgets");p.change("compact");assert_eq!(Personalization::decode(&p.encode()),Some(p));assert!(!p.change("exec"));p.change("reset");assert_eq!(p,Personalization::default());}
 #[test] fn rejects_corruption(){for s in ["","2 0 0 0 0 0","1 4 0 0 0 0","1 0 3 0 0 0","1 0 0 2 0 0","1 0 0 0 0 0 x"]{assert!(Personalization::decode(s).is_none());}}
 #[test] fn atomic_and_symlink(){let dir=std::env::temp_dir().join(format!("cs-personal-{}",std::process::id()));fs::create_dir_all(&dir).unwrap();let path=dir.join("prefs");let mut p=Personalization::default();p.change("wallpaper");save(&path,p).unwrap();assert_eq!(load(&path),Some(p));p.change("motion");save(&path,p).unwrap();assert_eq!(load(&path),Some(p));#[cfg(unix)]{let alias=dir.join("alias");std::os::unix::fs::symlink(&path,&alias).unwrap();assert!(load(&alias).is_none());}fs::remove_dir_all(dir).unwrap();}
}

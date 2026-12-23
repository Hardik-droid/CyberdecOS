//! Touch-first virtual keyboard state machine and layout logic for CyberDeck OS.
//!
//! Pure `std` Rust with zero `unsafe` code and zero external crate dependencies.
//! Decoupled from the Slint runtime so modifier semantics, terminal sequences,
//! responsive sizing, and password redaction are unit-testable on any host.

use std::fmt;

/// Default keyboard height fraction of viewport height in landscape mode.
pub const DEFAULT_HEIGHT_FRACTION_LANDSCAPE: f32 = 0.40;
/// Default keyboard height fraction of viewport height in portrait mode.
pub const DEFAULT_HEIGHT_FRACTION_PORTRAIT: f32 = 0.36;

/// Minimum allowed keyboard height fraction in landscape mode.
pub const MIN_HEIGHT_FRACTION_LANDSCAPE: f32 = 0.30;
/// Maximum allowed keyboard height fraction in landscape mode.
pub const MAX_HEIGHT_FRACTION_LANDSCAPE: f32 = 0.50;

/// Minimum allowed keyboard height fraction in portrait mode.
pub const MIN_HEIGHT_FRACTION_PORTRAIT: f32 = 0.25;
/// Maximum allowed keyboard height fraction in portrait mode.
pub const MAX_HEIGHT_FRACTION_PORTRAIT: f32 = 0.50;

/// Initial delay before repeating Backspace on long press (milliseconds).
pub const BACKSPACE_REPEAT_DELAY_MS: u64 = 400;
/// Interval between repeated Backspace actions while held (milliseconds).
pub const BACKSPACE_REPEAT_INTERVAL_MS: u64 = 55;

/// Active on-screen keyboard layout.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum KeyboardLayout {
    #[default]
    Qwerty,
    Symbols,
    Numeric,
    Terminal,
}

impl KeyboardLayout {
    /// Returns the canonical string identifier shared with the Slint UI.
    #[must_use]
    pub const fn as_str(self) -> &'static str {
        match self {
            Self::Qwerty => "qwerty",
            Self::Symbols => "symbols",
            Self::Numeric => "numeric",
            Self::Terminal => "terminal",
        }
    }

    /// Parses a layout identifier emitted by the Slint UI.
    #[must_use]
    pub fn from_id(id: &str) -> Option<Self> {
        match id.trim().to_ascii_lowercase().as_str() {
            "qwerty" => Some(Self::Qwerty),
            "symbols" => Some(Self::Symbols),
            "numeric" => Some(Self::Numeric),
            "terminal" => Some(Self::Terminal),
            _ => None,
        }
    }
}

/// Logical key press accepted by [`KeyboardState::press_key`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyKind {
    Char,
    Shift,
    CapsLock,
    Backspace,
    Enter,
    Tab,
    Space,
    LayoutSwitch,
    Ctrl,
    Alt,
    Esc,
    ArrowUp,
    ArrowDown,
    ArrowLeft,
    ArrowRight,
    Home,
    End,
    PageUp,
    PageDown,
    Delete,
    Function(u8),
    Hide,
    Confirm,
}

/// Output event produced by [`KeyboardState::press_key`].
///
/// Implements a redacting [`fmt::Debug`] so keystrokes are never leaked into logs.
#[derive(Clone, PartialEq, Eq)]
pub enum KeyOutput {
    None,
    Text(String),
    Backspace,
    Enter,
    Tab,
    Escape,
    ControlSeq { key: char, ctrl: bool, alt: bool },
    NamedKey(&'static str),
    Confirm,
    Hide,
    LayoutChanged(KeyboardLayout),
}

impl fmt::Debug for KeyOutput {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::None => f.write_str("None"),
            Self::Text(_) => f.write_str("Text(\"<redacted>\")"),
            Self::Backspace => f.write_str("Backspace"),
            Self::Enter => f.write_str("Enter"),
            Self::Tab => f.write_str("Tab"),
            Self::Escape => f.write_str("Escape"),
            Self::ControlSeq { ctrl, alt, .. } => f
                .debug_struct("ControlSeq")
                .field("key", &"<redacted>")
                .field("ctrl", ctrl)
                .field("alt", alt)
                .finish(),
            Self::NamedKey(name) => f.debug_tuple("NamedKey").field(name).finish(),
            Self::Confirm => f.write_str("Confirm"),
            Self::Hide => f.write_str("Hide"),
            Self::LayoutChanged(layout) => f.debug_tuple("LayoutChanged").field(layout).finish(),
        }
    }
}

/// Stateful controller for the virtual keyboard.
///
/// Stores only layout, modifier flags, visibility, and responsive sizing hints.
/// Never stores typed text or keystroke history.
#[derive(Clone, PartialEq)]
pub struct KeyboardState {
    pub layout: KeyboardLayout,
    pub shift_active: bool,
    pub caps_lock: bool,
    pub ctrl_active: bool,
    pub alt_active: bool,
    pub visible: bool,
    pub password_mode: bool,
    pub height_fraction_landscape: f32,
    pub height_fraction_portrait: f32,
}

impl fmt::Debug for KeyboardState {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("KeyboardState")
            .field("layout", &self.layout)
            .field("shift_active", &self.shift_active)
            .field("caps_lock", &self.caps_lock)
            .field("ctrl_active", &self.ctrl_active)
            .field("alt_active", &self.alt_active)
            .field("visible", &self.visible)
            .field("password_mode", &"<redacted>")
            .field("height_fraction_landscape", &self.height_fraction_landscape)
            .field("height_fraction_portrait", &self.height_fraction_portrait)
            .finish()
    }
}

impl Default for KeyboardState {
    fn default() -> Self {
        Self::new()
    }
}

impl KeyboardState {
    /// Creates a new keyboard state with QWERTY layout and CyberDeck default heights.
    #[must_use]
    pub fn new() -> Self {
        Self {
            layout: KeyboardLayout::Qwerty,
            shift_active: false,
            caps_lock: false,
            ctrl_active: false,
            alt_active: false,
            visible: false,
            password_mode: false,
            height_fraction_landscape: DEFAULT_HEIGHT_FRACTION_LANDSCAPE,
            height_fraction_portrait: DEFAULT_HEIGHT_FRACTION_PORTRAIT,
        }
    }

    /// Switches to `layout`, clearing one-shot Shift and terminal modifiers when leaving Terminal.
    pub fn set_layout(&mut self, layout: KeyboardLayout) -> KeyOutput {
        self.layout = layout;
        self.shift_active = false;
        if layout != KeyboardLayout::Terminal {
            self.ctrl_active = false;
            self.alt_active = false;
        }
        KeyOutput::LayoutChanged(layout)
    }

    /// Returns true when alphabetic output should be uppercase (`shift_active ^ caps_lock`).
    #[must_use]
    pub const fn effective_uppercase(&self) -> bool {
        self.shift_active != self.caps_lock
    }

    /// Clears transient one-shot modifiers (`shift_active`, `ctrl_active`, `alt_active`).
    /// Does not modify `caps_lock`.
    pub fn clear_modifiers(&mut self) {
        self.shift_active = false;
        self.ctrl_active = false;
        self.alt_active = false;
    }

    /// Returns a masked representation containing one bullet per Unicode scalar value.
    #[must_use]
    pub fn mask_password(s: &str) -> String {
        let len = s.chars().count();
        let mut masked = String::with_capacity(len * '•'.len_utf8());
        for _ in 0..len {
            masked.push('•');
        }
        masked
    }

    /// Processes a logical key press and returns the resulting output event.
    pub fn press_key(&mut self, kind: KeyKind, text: &str) -> KeyOutput {
        match kind {
            KeyKind::Shift => {
                self.shift_active = !self.shift_active;
                KeyOutput::None
            }
            KeyKind::CapsLock => {
                self.caps_lock = !self.caps_lock;
                KeyOutput::None
            }
            KeyKind::Ctrl => {
                self.ctrl_active = !self.ctrl_active;
                KeyOutput::None
            }
            KeyKind::Alt => {
                self.alt_active = !self.alt_active;
                KeyOutput::None
            }
            KeyKind::Backspace => KeyOutput::Backspace,
            KeyKind::Enter => {
                self.clear_modifiers();
                KeyOutput::Enter
            }
            KeyKind::Tab => {
                self.clear_modifiers();
                KeyOutput::Tab
            }
            KeyKind::Space => {
                if self.ctrl_active || self.alt_active {
                    let ctrl = self.ctrl_active;
                    let alt = self.alt_active;
                    self.clear_modifiers();
                    KeyOutput::ControlSeq {
                        key: ' ',
                        ctrl,
                        alt,
                    }
                } else {
                    self.shift_active = false;
                    KeyOutput::Text(" ".to_owned())
                }
            }
            KeyKind::LayoutSwitch => match KeyboardLayout::from_id(text) {
                Some(layout) => self.set_layout(layout),
                None => KeyOutput::None,
            },
            KeyKind::Esc => {
                self.clear_modifiers();
                KeyOutput::Escape
            }
            KeyKind::ArrowUp => KeyOutput::NamedKey("ArrowUp"),
            KeyKind::ArrowDown => KeyOutput::NamedKey("ArrowDown"),
            KeyKind::ArrowLeft => KeyOutput::NamedKey("ArrowLeft"),
            KeyKind::ArrowRight => KeyOutput::NamedKey("ArrowRight"),
            KeyKind::Home => KeyOutput::NamedKey("Home"),
            KeyKind::End => KeyOutput::NamedKey("End"),
            KeyKind::PageUp => KeyOutput::NamedKey("PageUp"),
            KeyKind::PageDown => KeyOutput::NamedKey("PageDown"),
            KeyKind::Delete => KeyOutput::NamedKey("Delete"),
            KeyKind::Function(n) => {
                function_key_name(n).map_or(KeyOutput::None, KeyOutput::NamedKey)
            }
            KeyKind::Hide => {
                self.visible = false;
                self.clear_modifiers();
                KeyOutput::Hide
            }
            KeyKind::Confirm => {
                self.clear_modifiers();
                KeyOutput::Confirm
            }
            KeyKind::Char => {
                if text.is_empty() {
                    return KeyOutput::None;
                }
                if self.ctrl_active || self.alt_active {
                    let Some(raw_ch) = text.chars().next() else {
                        return KeyOutput::None;
                    };
                    let key = if raw_ch.is_ascii_alphabetic() {
                        if self.effective_uppercase() {
                            raw_ch.to_ascii_uppercase()
                        } else {
                            raw_ch.to_ascii_lowercase()
                        }
                    } else {
                        raw_ch
                    };
                    let ctrl = self.ctrl_active;
                    let alt = self.alt_active;
                    self.clear_modifiers();
                    return KeyOutput::ControlSeq { key, ctrl, alt };
                }

                let output = if self.layout == KeyboardLayout::Qwerty {
                    if self.effective_uppercase() {
                        text.to_uppercase()
                    } else {
                        text.to_lowercase()
                    }
                } else {
                    text.to_owned()
                };
                self.shift_active = false;
                KeyOutput::Text(output)
            }
        }
    }

    /// Applies a [`KeyOutput`] to a caller-owned UTF-8 text buffer.
    ///
    /// In `password_mode`, `Enter`, `Confirm`, and `Escape` clear the buffer so
    /// sensitive input is not retained after submission or cancellation.
    pub fn apply_to_buffer(&mut self, buf: &mut String, output: &KeyOutput) {
        match output {
            KeyOutput::Text(text) => buf.push_str(text),
            KeyOutput::Backspace => {
                let _ = buf.pop();
            }
            KeyOutput::Tab => buf.push('\t'),
            KeyOutput::Enter => {
                if self.password_mode {
                    buf.clear();
                } else {
                    buf.push('\n');
                }
            }
            KeyOutput::Confirm | KeyOutput::Escape => {
                if self.password_mode {
                    buf.clear();
                }
            }
            KeyOutput::None
            | KeyOutput::ControlSeq { .. }
            | KeyOutput::NamedKey(_)
            | KeyOutput::Hide
            | KeyOutput::LayoutChanged(_) => {}
        }
    }

    /// Computes the recommended keyboard height in pixels for the given viewport size.
    ///
    /// Landscape (`viewport_w >= viewport_h`) clamps `height_fraction_landscape` to `0.30..=0.50`.
    /// Portrait (`viewport_h > viewport_w`) clamps `height_fraction_portrait` to `0.25..=0.50`.
    #[must_use]
    pub fn recommended_height_px(&self, viewport_w: f32, viewport_h: f32) -> f32 {
        if !viewport_w.is_finite()
            || !viewport_h.is_finite()
            || viewport_w <= 0.0
            || viewport_h <= 0.0
        {
            return 0.0;
        }
        let fraction = if viewport_h > viewport_w {
            let f = if self.height_fraction_portrait.is_finite() {
                self.height_fraction_portrait
            } else {
                DEFAULT_HEIGHT_FRACTION_PORTRAIT
            };
            f.clamp(MIN_HEIGHT_FRACTION_PORTRAIT, MAX_HEIGHT_FRACTION_PORTRAIT)
        } else {
            let f = if self.height_fraction_landscape.is_finite() {
                self.height_fraction_landscape
            } else {
                DEFAULT_HEIGHT_FRACTION_LANDSCAPE
            };
            f.clamp(MIN_HEIGHT_FRACTION_LANDSCAPE, MAX_HEIGHT_FRACTION_LANDSCAPE)
        };
        viewport_h * fraction
    }

    /// Initial delay before Backspace auto-repeat begins (400 ms).
    #[must_use]
    pub const fn backspace_repeat_delay_ms() -> u64 {
        BACKSPACE_REPEAT_DELAY_MS
    }

    /// Repeat interval for Backspace auto-repeat while held (55 ms).
    #[must_use]
    pub const fn backspace_repeat_interval_ms() -> u64 {
        BACKSPACE_REPEAT_INTERVAL_MS
    }
}

const fn function_key_name(n: u8) -> Option<&'static str> {
    match n {
        1 => Some("F1"),
        2 => Some("F2"),
        3 => Some("F3"),
        4 => Some("F4"),
        5 => Some("F5"),
        6 => Some("F6"),
        7 => Some("F7"),
        8 => Some("F8"),
        9 => Some("F9"),
        10 => Some("F10"),
        11 => Some("F11"),
        12 => Some("F12"),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn qwerty_lowercase_and_one_shot_shift_autoclears() {
        let mut kb = KeyboardState::new();
        assert_eq!(kb.layout, KeyboardLayout::Qwerty);
        assert_eq!(
            kb.press_key(KeyKind::Char, "a"),
            KeyOutput::Text("a".to_owned())
        );

        // One-shot Shift uppercases exactly one character, then clears itself.
        assert_eq!(kb.press_key(KeyKind::Shift, ""), KeyOutput::None);
        assert!(kb.shift_active);
        assert_eq!(
            kb.press_key(KeyKind::Char, "b"),
            KeyOutput::Text("B".to_owned())
        );
        assert!(!kb.shift_active);
        assert_eq!(
            kb.press_key(KeyKind::Char, "c"),
            KeyOutput::Text("c".to_owned())
        );

        // Toggling Shift twice cancels it.
        assert_eq!(kb.press_key(KeyKind::Shift, ""), KeyOutput::None);
        assert_eq!(kb.press_key(KeyKind::Shift, ""), KeyOutput::None);
        assert!(!kb.shift_active);
        assert_eq!(
            kb.press_key(KeyKind::Char, "d"),
            KeyOutput::Text("d".to_owned())
        );
    }

    #[test]
    fn caps_lock_toggles_and_shift_inverts_caps_lock() {
        let mut kb = KeyboardState::new();
        assert_eq!(kb.press_key(KeyKind::CapsLock, ""), KeyOutput::None);
        assert!(kb.caps_lock);
        assert_eq!(
            kb.press_key(KeyKind::Char, "x"),
            KeyOutput::Text("X".to_owned())
        );
        assert!(kb.caps_lock);

        // Shift temporarily inverts Caps Lock to lowercase for one character.
        assert_eq!(kb.press_key(KeyKind::Shift, ""), KeyOutput::None);
        assert_eq!(
            kb.press_key(KeyKind::Char, "y"),
            KeyOutput::Text("y".to_owned())
        );
        assert!(!kb.shift_active);
        assert!(kb.caps_lock);
        assert_eq!(
            kb.press_key(KeyKind::Char, "z"),
            KeyOutput::Text("Z".to_owned())
        );

        // Clear transient modifiers must keep Caps Lock engaged.
        kb.shift_active = true;
        kb.ctrl_active = true;
        kb.alt_active = true;
        kb.clear_modifiers();
        assert!(!kb.shift_active);
        assert!(!kb.ctrl_active);
        assert!(!kb.alt_active);
        assert!(kb.caps_lock);

        assert_eq!(kb.press_key(KeyKind::CapsLock, ""), KeyOutput::None);
        assert!(!kb.caps_lock);
        assert_eq!(
            kb.press_key(KeyKind::Char, "a"),
            KeyOutput::Text("a".to_owned())
        );
    }

    #[test]
    fn symbols_layout_switching_and_punctuation_output() {
        let mut kb = KeyboardState::new();
        let switched = kb.press_key(KeyKind::LayoutSwitch, "symbols");
        assert_eq!(switched, KeyOutput::LayoutChanged(KeyboardLayout::Symbols));
        assert_eq!(kb.layout, KeyboardLayout::Symbols);

        for sym in [
            "!", "@", "#", "$", "%", "^", "&", "*", "(", ")", "\\", "\"", "`", "|",
        ] {
            assert_eq!(
                kb.press_key(KeyKind::Char, sym),
                KeyOutput::Text(sym.to_owned())
            );
        }

        // Unknown layout id does not change the active layout.
        assert_eq!(
            kb.press_key(KeyKind::LayoutSwitch, "bogus"),
            KeyOutput::None
        );
        assert_eq!(kb.layout, KeyboardLayout::Symbols);
    }

    #[test]
    fn numeric_keypad_output_and_confirm() {
        let mut kb = KeyboardState::new();
        assert_eq!(
            kb.set_layout(KeyboardLayout::Numeric),
            KeyOutput::LayoutChanged(KeyboardLayout::Numeric)
        );

        let mut buf = String::new();
        for digit in ["1", "2", ".", "5", "0"] {
            let out = kb.press_key(KeyKind::Char, digit);
            assert_eq!(out, KeyOutput::Text(digit.to_owned()));
            kb.apply_to_buffer(&mut buf, &out);
        }
        assert_eq!(buf, "12.50");

        let confirm = kb.press_key(KeyKind::Confirm, "");
        assert_eq!(confirm, KeyOutput::Confirm);
        kb.apply_to_buffer(&mut buf, &confirm);
        assert_eq!(buf, "12.50");
    }

    #[test]
    fn terminal_control_sequences_navigation_and_function_keys() {
        let mut kb = KeyboardState::new();
        kb.set_layout(KeyboardLayout::Terminal);

        // Ctrl+C
        assert_eq!(kb.press_key(KeyKind::Ctrl, ""), KeyOutput::None);
        assert_eq!(
            kb.press_key(KeyKind::Char, "c"),
            KeyOutput::ControlSeq {
                key: 'c',
                ctrl: true,
                alt: false,
            }
        );
        assert!(!kb.ctrl_active);

        // Alt+X
        assert_eq!(kb.press_key(KeyKind::Alt, ""), KeyOutput::None);
        assert_eq!(
            kb.press_key(KeyKind::Char, "X"),
            KeyOutput::ControlSeq {
                key: 'x',
                ctrl: false,
                alt: true,
            }
        );
        assert!(!kb.alt_active);

        // Esc clears pending modifiers.
        kb.ctrl_active = true;
        kb.alt_active = true;
        assert_eq!(kb.press_key(KeyKind::Esc, ""), KeyOutput::Escape);
        assert!(!kb.ctrl_active);
        assert!(!kb.alt_active);

        // Navigation keys.
        assert_eq!(
            kb.press_key(KeyKind::ArrowUp, ""),
            KeyOutput::NamedKey("ArrowUp")
        );
        assert_eq!(
            kb.press_key(KeyKind::ArrowDown, ""),
            KeyOutput::NamedKey("ArrowDown")
        );
        assert_eq!(
            kb.press_key(KeyKind::ArrowLeft, ""),
            KeyOutput::NamedKey("ArrowLeft")
        );
        assert_eq!(
            kb.press_key(KeyKind::ArrowRight, ""),
            KeyOutput::NamedKey("ArrowRight")
        );
        assert_eq!(kb.press_key(KeyKind::Home, ""), KeyOutput::NamedKey("Home"));
        assert_eq!(kb.press_key(KeyKind::End, ""), KeyOutput::NamedKey("End"));
        assert_eq!(
            kb.press_key(KeyKind::PageUp, ""),
            KeyOutput::NamedKey("PageUp")
        );
        assert_eq!(
            kb.press_key(KeyKind::PageDown, ""),
            KeyOutput::NamedKey("PageDown")
        );
        assert_eq!(
            kb.press_key(KeyKind::Delete, ""),
            KeyOutput::NamedKey("Delete")
        );

        // Function keys F1-F12 and invalid bounds.
        let expected = [
            "F1", "F2", "F3", "F4", "F5", "F6", "F7", "F8", "F9", "F10", "F11", "F12",
        ];
        for (idx, name) in expected.iter().enumerate() {
            let n = (idx + 1) as u8;
            assert_eq!(
                kb.press_key(KeyKind::Function(n), ""),
                KeyOutput::NamedKey(name)
            );
        }
        assert_eq!(kb.press_key(KeyKind::Function(0), ""), KeyOutput::None);
        assert_eq!(kb.press_key(KeyKind::Function(13), ""), KeyOutput::None);
    }

    #[test]
    fn backspace_repeat_timing_and_utf8_safe_buffer_ops() {
        assert_eq!(KeyboardState::backspace_repeat_delay_ms(), 400);
        assert_eq!(KeyboardState::backspace_repeat_interval_ms(), 55);

        let mut kb = KeyboardState::new();
        let mut buf = String::from("aé");

        let tab = kb.press_key(KeyKind::Tab, "");
        kb.apply_to_buffer(&mut buf, &tab);
        let rocket = kb.press_key(KeyKind::Char, "🚀");
        kb.apply_to_buffer(&mut buf, &rocket);
        let enter = kb.press_key(KeyKind::Enter, "");
        kb.apply_to_buffer(&mut buf, &enter);
        assert_eq!(buf, "aé\t🚀\n");

        // Pop newline, 4-byte emoji, tab, 2-byte 'é', 'a', then safe empty pop.
        for expected in ["aé\t🚀", "aé\t", "aé", "a", "", ""] {
            let bs = kb.press_key(KeyKind::Backspace, "");
            kb.apply_to_buffer(&mut buf, &bs);
            assert_eq!(buf, expected);
        }
    }

    #[test]
    fn responsive_heights_landscape_portrait_and_clamping() {
        let mut kb = KeyboardState::new();
        let land_h = kb.recommended_height_px(1280.0, 800.0);
        assert!((land_h - 320.0).abs() < 0.01);

        let port_h = kb.recommended_height_px(800.0, 1280.0);
        assert!((port_h - 460.8).abs() < 0.01);

        // Out-of-range values clamp cleanly.
        kb.height_fraction_landscape = 0.10;
        assert!((kb.recommended_height_px(1280.0, 800.0) - 240.0).abs() < 0.01);
        kb.height_fraction_landscape = 0.90;
        assert!((kb.recommended_height_px(1280.0, 800.0) - 400.0).abs() < 0.01);

        kb.height_fraction_portrait = 0.05;
        assert!((kb.recommended_height_px(800.0, 1280.0) - 320.0).abs() < 0.01);
        kb.height_fraction_portrait = 0.85;
        assert!((kb.recommended_height_px(800.0, 1280.0) - 640.0).abs() < 0.01);

        // Invalid dimensions return 0.0.
        assert_eq!(kb.recommended_height_px(0.0, 800.0), 0.0);
        assert_eq!(kb.recommended_height_px(1280.0, f32::NAN), 0.0);
    }

    #[test]
    fn password_masking_clearing_and_debug_redaction() {
        let secret = "Sup3rS3cret!é";
        let masked = KeyboardState::mask_password(secret);
        assert_eq!(masked.chars().count(), secret.chars().count());
        assert!(masked.chars().all(|c| c == '•'));
        for ch in secret.chars() {
            assert!(!masked.contains(ch));
        }

        let mut kb = KeyboardState::new();
        kb.password_mode = true;
        let mut buf = String::from(secret);
        let enter = kb.press_key(KeyKind::Enter, "");
        kb.apply_to_buffer(&mut buf, &enter);
        assert!(buf.is_empty());

        let state_dbg = format!("{kb:?}");
        assert!(state_dbg.contains("<redacted>"));
        assert!(!state_dbg.contains("password_mode: true"));

        let text_dbg = format!("{:?}", KeyOutput::Text(secret.to_owned()));
        assert!(!text_dbg.contains(secret));
        assert!(text_dbg.contains("<redacted>"));

        let ctrl_dbg = format!(
            "{:?}",
            KeyOutput::ControlSeq {
                key: 'p',
                ctrl: true,
                alt: false,
            }
        );
        assert!(!ctrl_dbg.contains("'p'"));
        assert!(ctrl_dbg.contains("<redacted>"));
    }
}

//! Strict CLI argument parser for `cyberdeck-shell`.
//!
//! Supports `--view overview|settings|network|files|gaming` (or `--view=<value>`) and `--help`/`-h`.
//! Unknown flags, duplicate options, missing values, and unexpected positional arguments
//! are rejected explicitly with a non-zero exit code. Zero shell execution.

use std::fmt;

/// Initial view/focus target accepted by `--view`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum ShellView {
    #[default]
    Overview,
    Settings,
    Network,
    Files,
    Gaming,
}

impl ShellView {
    /// Parse an exact lowercase view name.
    pub fn parse(raw: &str) -> Result<Self, CliError> {
        match raw {
            "overview" => Ok(Self::Overview),
            "settings" => Ok(Self::Settings),
            "network" => Ok(Self::Network),
            "files" => Ok(Self::Files),
            "gaming" => Ok(Self::Gaming),
            other => Err(CliError::InvalidViewValue(other.to_owned())),
        }
    }

    /// Canonical app entry ID to focus on startup, if a specific view was requested.
    pub fn initial_app_id(self) -> Option<&'static str> {
        match self {
            Self::Overview => None,
            Self::Settings => Some("settings"),
            Self::Network => Some("network"),
            Self::Files => Some("files"),
            Self::Gaming => Some("gaming"),
        }
    }

    /// Short display label used in honest startup status notices.
    pub fn label(self) -> &'static str {
        match self {
            Self::Overview => "Overview",
            Self::Settings => "Settings",
            Self::Network => "Network",
            Self::Files => "Files",
            Self::Gaming => "Gaming",
        }
    }
}

/// Parsed command-line action for `cyberdeck-shell`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum CliAction {
    Run { view: ShellView },
    Help,
}

/// Structured CLI argument errors (mapped to process exit code 2).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CliError {
    MissingViewValue,
    InvalidViewValue(String),
    DuplicateViewFlag,
    UnknownArgument(String),
}

impl fmt::Display for CliError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::MissingViewValue => f.write_str(
                "missing value for --view (expected overview, settings, network, files, or gaming)",
            ),
            Self::InvalidViewValue(val) => {
                write!(
                    f,
                    "invalid --view value '{val}' (expected overview, settings, network, files, or gaming)"
                )
            }
            Self::DuplicateViewFlag => f.write_str("--view may only be specified once"),
            Self::UnknownArgument(arg) => write!(f, "unknown argument '{arg}'"),
        }
    }
}

impl std::error::Error for CliError {}

/// Usage text printed on `--help`/`-h` or after invalid CLI input.
pub fn usage_text() -> &'static str {
    "Usage: cyberdeck-shell [--view overview|settings|network|files|gaming] [--help]\n\
\n\
Options:\n\
  --view <view>   Select initial shell focus: overview (default), settings, network, files, or gaming.\n\
  -h, --help      Print this help text and exit 0.\n"
}

/// Parse command-line arguments excluding `argv[0]`.
pub fn parse_args<I, S>(args: I) -> Result<CliAction, CliError>
where
    I: IntoIterator<Item = S>,
    S: AsRef<str>,
{
    let mut iter = args.into_iter();
    let mut view: Option<ShellView> = None;

    while let Some(raw_arg) = iter.next() {
        let arg = raw_arg.as_ref();
        if arg == "-h" || arg == "--help" {
            return Ok(CliAction::Help);
        }
        if arg == "--view" {
            if view.is_some() {
                return Err(CliError::DuplicateViewFlag);
            }
            let Some(raw_val) = iter.next() else {
                return Err(CliError::MissingViewValue);
            };
            let val = raw_val.as_ref();
            if val.is_empty() || val.starts_with('-') {
                return Err(CliError::MissingViewValue);
            }
            view = Some(ShellView::parse(val)?);
            continue;
        }
        if let Some(val) = arg.strip_prefix("--view=") {
            if view.is_some() {
                return Err(CliError::DuplicateViewFlag);
            }
            if val.is_empty() {
                return Err(CliError::MissingViewValue);
            }
            view = Some(ShellView::parse(val)?);
            continue;
        }
        return Err(CliError::UnknownArgument(arg.to_owned()));
    }

    Ok(CliAction::Run {
        view: view.unwrap_or_default(),
    })
}

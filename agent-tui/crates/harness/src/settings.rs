//! The `[harness.claude]` table: what Claude Code is launched with.

use std::path::{Path, PathBuf};

use agent_core::paths::{Typed, typed_path};
use serde::Deserialize;

/// What an agent is launched with. The defaults add nothing to what Claude
/// Code does by itself.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ClaudeSettings {
    /// `--permission-mode`, or `None` for Claude Code's own setting.
    pub permission_mode: Option<Word>,
    /// Directories an agent may write to besides its checkout and scratch
    /// directory.
    pub add_dirs: Vec<PathBuf>,
    /// The model for one-off questions, such as naming an agent.
    pub quick_model: Word,
}

impl Default for ClaudeSettings {
    fn default() -> Self {
        Self {
            permission_mode: None,
            add_dirs: Vec::new(),
            quick_model: Word("haiku".into()),
        }
    }
}

/// The value of a command-line flag: never empty, and never read as a flag
/// itself. Claude Code says which values it knows.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(try_from = "String")]
pub struct Word(String);

impl Word {
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl TryFrom<String> for Word {
    type Error = String;

    fn try_from(text: String) -> Result<Self, String> {
        if text.is_empty() || text.starts_with('-') || text.contains(char::is_whitespace) {
            return Err(format!(
                "{text:?} must be one word that doesn't start with '-'"
            ));
        }
        Ok(Self(text))
    }
}

#[derive(Debug, thiserror::Error)]
pub enum SettingsError {
    #[error("harness.claude: {0}")]
    Toml(#[from] toml::de::Error),
    #[error("harness.claude.add_dirs: {0:?} must be absolute, or start with ~/")]
    Dir(String),
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Raw {
    permission_mode: Option<Word>,
    #[serde(default)]
    add_dirs: Vec<String>,
    quick_model: Option<Word>,
}

impl ClaudeSettings {
    pub fn parse(table: toml::Table, home: &Path) -> Result<Self, SettingsError> {
        let raw: Raw = table.try_into()?;
        let add_dirs = raw
            .add_dirs
            .into_iter()
            .map(|dir| {
                if !dir.starts_with(['/', '~']) {
                    return Err(SettingsError::Dir(dir));
                }
                match typed_path(&dir, home, Some(home)) {
                    Some(Typed::Path(path)) => Ok(path),
                    Some(Typed::Unsupported | Typed::NoHome) | None => Err(SettingsError::Dir(dir)),
                }
            })
            .collect::<Result<_, _>>()?;
        Ok(Self {
            permission_mode: raw.permission_mode,
            add_dirs,
            quick_model: raw.quick_model.unwrap_or(Self::default().quick_model),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parse(text: &str) -> Result<ClaudeSettings, SettingsError> {
        ClaudeSettings::parse(text.parse().expect("toml"), Path::new("/h"))
    }

    #[test]
    fn an_empty_table_leaves_the_permission_mode_to_claude_and_adds_no_directory() {
        let settings = parse("").expect("parses");
        assert_eq!(settings, ClaudeSettings::default());
        assert_eq!(settings.permission_mode, None);
        assert_eq!(settings.add_dirs, Vec::<PathBuf>::new());
    }

    #[test]
    fn every_field_can_be_chosen_and_a_tilde_is_the_home_directory() {
        let settings = parse(
            "permission_mode = 'auto'\nadd_dirs = ['/tmp', '~/notes']\nquick_model = 'sonnet'",
        )
        .expect("parses");
        assert_eq!(
            settings.permission_mode.as_ref().map(Word::as_str),
            Some("auto")
        );
        assert_eq!(
            settings.add_dirs,
            [PathBuf::from("/tmp"), PathBuf::from("/h/notes")]
        );
        assert_eq!(settings.quick_model.as_str(), "sonnet");
    }

    #[test]
    fn a_value_that_could_be_read_as_a_flag_and_a_relative_directory_are_refused() {
        for bad in [
            "permission_mode = ''",
            "permission_mode = '--resume'",
            "quick_model = 'a b'",
            "add_dirs = ['tmp']",
            "add_dirs = ['~bob/x']",
            "nope = 1",
        ] {
            assert!(parse(bad).is_err(), "{bad}");
        }
    }
}

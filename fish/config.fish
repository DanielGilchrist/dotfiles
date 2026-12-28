set CONFIG_DIR "$HOME/.config"

test -f $CONFIG_DIR/fish/alias.fish; and source $CONFIG_DIR/fish/alias.fish

if test -d $CONFIG_DIR/fish/secret
  for f in $CONFIG_DIR/fish/secret/**/*.fish
    source $f
  end
end

switch (uname)
  case Darwin
    source $CONFIG_DIR/fish/config/macos.fish
  case Linux
    source $CONFIG_DIR/fish/config/linux.fish
end

test -f "$HOME/.cargo/env.fish"; and source "$HOME/.cargo/env.fish"

set -gx MAKEFLAGS "-j$(nproc)"
set -gx XDG_CONFIG_HOME $CONFIG_DIR
set -gx EDITOR (which nvim)
set -gx MANPAGER 'nvim +Man!'
set -gx RAINFROG_CONFIG "$CONFIG_DIR/rainfrog"

set -gx OPENCODE_DISABLE_CLAUDE_CODE true

if type -q mise
  if status is-interactive
    mise activate fish | source
  else
    mise activate fish --shims | source
  end
end

if status is-interactive
  # Commands to run in interactive sessions can go here
end

# Fix tide prompt icon on Fish 4.3+ (https://github.com/IlanCosman/tide/issues/622)
set -gx tide_character_vi_icon_default "❯"

export PATH="$HOME/.local/bin:$PATH"

_if_installed "$PERSONAL_DIR/thefug/target/release/thefug" init fish | source
_if_installed "$PERSONAL_DIR/tanda_cli/bin/tanda_cli" completions fish | source


# Added by Antigravity CLI installer
set -gx PATH "/Users/daniel/.local/bin" $PATH

# opencode
fish_add_path /Users/daniel/.opencode/bin

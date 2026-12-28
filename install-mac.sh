#!/bin/bash

CONFIG_DIR="$HOME/.config"
BACKUP_DIR="$HOME/.oldconfig"
DOTFILES_REPO="https://github.com/DanielGilchrist/dotfiles.git"

command_exists() {
  command -v "$1" >/dev/null 2>&1
}

install_brew_package() {
  local package="$1"
  local executable="${2:-$1}"
  if command_exists $executable; then
    echo "$executable is already installed."
  else
    echo "Installing $package..."
    brew install $package
  fi
}

install_brew_cask() {
  local cask="$1"
  local executable="${2:-$1}"
  if command_exists $executable; then
    echo "$executable is already installed."
  else
    echo "Installing $cask cask..."
    brew install --cask $cask
  fi
}

is_dotfiles_repo() {
  if [ -d "$CONFIG_DIR/.git" ]; then
    cd "$CONFIG_DIR"
    remote_url=$(git remote get-url origin 2>/dev/null)
    if [ "$remote_url" = $DOTFILES_REPO ]; then
      return 0
    fi
  fi
  return 1
}

clone_dotfiles() {
  echo "Creating new config directory from dotfiles..."
  git clone --recurse-submodules "$DOTFILES_REPO" "$CONFIG_DIR"
}

if ! command_exists brew; then
  echo "Installing Homebrew..."
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
else
  echo "Homebrew is already installed."
fi

if [ -f "/opt/homebrew/bin/brew" ]; then
  eval "$(/opt/homebrew/bin/brew shellenv)" # Apple Silicon
elif [ -f "/usr/local/bin/brew" ]; then
  eval "$(/usr/local/bin/brew shellenv)"    # Intel
else
  echo "Error: Homebrew installation not found"
  exit 1
fi

if is_dotfiles_repo; then
  echo "dotfiles repository already exists in $CONFIG_DIR, skipping clone..."
elif [ -d "$CONFIG_DIR" ]; then
  read -p "$CONFIG_DIR already exists. Would you like to back it up and continue? (y/n) " -n 1 -r
  echo
  if [[ $REPLY =~ ^[Yy]$ ]]; then
    echo "Backing up existing config to $BACKUP_DIR..."
    mv "$CONFIG_DIR" "$BACKUP_DIR"
    clone_dotfiles
  else
    echo "Installation cancelled."
    exit 1
  fi
else
  echo "Creating new config directory from dotfiles..."
  clone_dotfiles
fi

echo
echo "Installing packages..."

install_brew_package fish
install_brew_cask wezterm@nightly wezterm
defaults write com.github.wez.wezterm ApplePressAndHoldEnabled -bool false
install_brew_package neovim nvim
install_brew_package gh
gh extension install dlvhdr/gh-dash
install_brew_package mise
install_brew_package pkgconf pkg-config
install_brew_package openssl@4 /opt/homebrew/opt/openssl@4/bin/openssl
install_brew_cask font-jetbrains-mono-nerd-font
install_brew_cask nikitabobko/tap/aerospace
install_brew_cask claude-code claude

install_brew_package fd
install_brew_package ripgrep rg
install_brew_package fzf
install_brew_package lazygit
install_brew_package jq

if ! command_exists spotatui; then
  echo "Installing spotatui..."
  brew tap LargeModGames/spotatui
  # Homebrew 6+ refuses third-party formulae until they are trusted
  brew trust --formula LargeModGames/spotatui/spotatui 2>/dev/null || true
  brew install LargeModGames/spotatui/spotatui
else
  echo "spotatui is already installed."
fi
install_brew_package watchman
install_brew_package imagemagick magick
install_brew_package ghostscript gs
install_brew_package anomalyco/tap/opencode opencode
install_brew_package libsixel
install_brew_package mpv
install_brew_package automake
install_brew_package btop
install_brew_package rainfrog
install_brew_package arduino-cli
install_brew_package lua-language-server
install_brew_package emmylua_ls
install_brew_package jetbrains/utils/kotlin-lsp kotlin-lsp
install_brew_package difftastic difft
install_brew_package 1jehuang/mmdr/mmdr mmdr

# Snacks looks for `mmdc` (the Node-based mermaid-cli) to render mermaid
# diagrams. Point it at mmdr (native Rust, no Node runtime) instead. The
# override in nvim's snacks.image config passes only mmdr-compatible args.
if command_exists mmdr && ! command_exists mmdc; then
  ln -sf "$(command -v mmdr)" "$(brew --prefix)/bin/mmdc"
fi

echo "Installing mise tools..."
mise install -y

# heucristic needs LLVM to build its macro helper. Homebrew's llvm is keg-only,
# so llvm-config isn't on PATH and command_exists can't detect it.
if brew list llvm >/dev/null 2>&1; then
  echo "llvm is already installed."
else
  echo "Installing llvm..."
  brew install llvm
fi

echo "Installing heucristic..."
fish -c heucristic_install

if ! command_exists rustup; then
  echo "Installing rustup..."
  curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
  echo "Installing Rust..."
  rustup default stable
else
  echo "rustup is already installed, updating stable toolchain..."
  rustup update stable
fi

rustup component add rust-analyzer

if ! command_exists tree-sitter; then
  echo "Installing tree-sitter-cli..."
  cargo install --locked tree-sitter-cli
else
  echo "tree-sitter-cli is already installed."
fi

if ! command_exists youtube-tui; then
  echo "Installing youtube-tui..."
  export PKG_CONFIG_PATH="/opt/homebrew/lib/pkgconfig:$PKG_CONFIG_PATH"
  export LIBRARY_PATH="/opt/homebrew/lib:$LIBRARY_PATH"
  cargo install --git https://github.com/Siriusmart/youtube-tui.git youtube-tui
else
  echo "youtube-tui is already installed."
fi

AGENT_DIR="${AGENT_DIR:-$HOME/repos/DanielGilchrist/agent}"
if [ -x "$AGENT_DIR/install.sh" ]; then
  echo "Installing agent..."
  "$AGENT_DIR/install.sh"
else
  echo "Skipping agent: no checkout at $AGENT_DIR"
fi

if ! grep -q fish /etc/shells; then
  echo "Adding fish to /etc/shells..."
  echo "$(which fish)" | sudo tee -a /etc/shells
fi

if [ "$SHELL" != "$(which fish)" ]; then
  echo "Setting fish as default shell..."
  chsh -s "$(which fish)"
fi

if [ ! -L "$HOME/.claude" ]; then
  if [ -d "$HOME/.claude" ]; then
    echo "Moving existing ~/.claude contents to $CONFIG_DIR/claude..."
    cp -rn "$HOME/.claude/." "$CONFIG_DIR/claude/" 2>/dev/null
    rm -rf "$HOME/.claude"
  fi
  echo "Symlinking ~/.claude -> $CONFIG_DIR/claude..."
  ln -s "$CONFIG_DIR/claude" "$HOME/.claude"
else
  echo "~/.claude symlink already exists."
fi

if [ ! -L "$HOME/.gemini" ]; then
  if [ -d "$HOME/.gemini" ]; then
    echo "Moving existing ~/.gemini contents to $CONFIG_DIR/gemini..."
    cp -rn "$HOME/.gemini/." "$CONFIG_DIR/gemini/" 2>/dev/null
    rm -rf "$HOME/.gemini"
  fi
  echo "Symlinking ~/.gemini -> $CONFIG_DIR/gemini..."
  ln -s "$CONFIG_DIR/gemini" "$HOME/.gemini"
else
  echo "~/.gemini symlink already exists."
fi

echo
echo "Installation complete!"
echo "Start a new terminal session to use fish shell."

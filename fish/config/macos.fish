_if_installed /opt/homebrew/bin/brew shellenv | source

if type -q mise
    set -gx JAVA_HOME (mise where java 2>/dev/null)
end

set -gx PKG_CONFIG_PATH /opt/homebrew/opt/openssl@4/lib/pkgconfig

alias nproc="sysctl -n hw.logicalcpu"

set -gx HOMEBREW_NO_AUTO_UPDATE 1
set -gx RUBY_CONFIGURE_OPTS --with-openssl-dir=/opt/homebrew/opt/openssl@3
set -gx ANDROID_HOME $HOME/Library/Android/sdk

set -gx PATH $PATH $ANDROID_HOME/emulator
set -gx PATH $PATH $ANDROID_HOME/platform-tools
set -gx PATH $PATH $ANDROID_HOME/cmdline-tools/latest/bin

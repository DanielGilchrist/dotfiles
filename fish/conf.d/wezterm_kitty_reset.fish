status is-interactive; or return

# WezTerm keeps a flagless kitty entry after fish's `CSI =0u`, so commands get kitty-encoded
# arrows (`\e[1;1A`). Remove once https://github.com/wezterm/wezterm/issues/7437 is fixed.
function __wezterm_kitty_reset --on-event fish_preexec
    printf '\e[<u'
end

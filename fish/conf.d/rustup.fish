# rustup writes this env file on install; a machine without rustup has none.
test -f "$HOME/.cargo/env.fish"; and source "$HOME/.cargo/env.fish"

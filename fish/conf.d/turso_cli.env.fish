# turso writes this env file on install; a machine without turso has none.
test -f "$HOME/.turso/env.fish"; and source "$HOME/.turso/env.fish"

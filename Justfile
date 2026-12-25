default:
    @just --list

# Start the TUI, optionally with a URL: just dev localhost:3000/users
[positional-arguments]
dev *args:
    zig build run -- "$@"

# Run the test suite
test:
    zig build test --summary all

# Build an optimized binary into zig-out/bin
release:
    zig build -Doptimize=ReleaseSafe

# Format all sources in place
fmt:
    zig fmt build.zig build.zig.zon src

# Check formatting without modifying files
fmt-check:
    zig fmt --check build.zig build.zig.zon src

# Preview the docs, with reload on save. Needs omint: https://github.com/dbrrt/openmint
docs:
    omint dev docs

# Check the docs, as CI does
docs-check:
    omint validate docs
    omint broken-links docs --check-anchors

# Build the home page and the docs into zig-out/site
site:
    rm -rf zig-out/site
    mkdir -p zig-out/site
    cp -r site/. zig-out/site
    omint build docs --out "{{justfile_directory()}}/zig-out/site/docs" --base-path /magellan/docs
    cp zig-out/site/docs/404.html zig-out/site/404.html

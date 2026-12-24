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

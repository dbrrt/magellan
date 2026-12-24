<h1 align="center">Magellan</h1>

<p align="center">
<b>An API client for your terminal, in the spirit of Postman and Insomnia.</b>
</p>

<p align="center">
  <a href="https://ziglang.org/download/"><img alt="Zig 0.16.0" src="https://img.shields.io/badge/zig-0.16.0-f7a41d.svg" /></a>
</p>

<p align="center">
<a href="#install">Install</a> ·
<a href="#features">Features</a> ·
<a href="#usage">Usage</a> ·
<a href="#build-from-source">Build from source</a>
</p>

```bash
magellan https://api.github.com/zen
```

## Install

Zig 0.16.0 is required. Magellan runs on Linux and macOS.

```bash
git clone https://github.com/dbrrt/magellan.git
cd magellan
zig build -Doptimize=ReleaseSafe
```

The binary is `zig-out/bin/magellan`.

## Features

- See every request in one table, with its status, time, size and age.
- Send several requests at once and keep working while they run.
- Filter the table with `/` and run commands with `:`, as in k9s.
- Read JSON indented, with every value as the server sent it.
- See a redirect as the server sent it. It is not followed.

## Usage

Requests are kept until you quit. A URL without a scheme uses https, or http on localhost. Headers go one per line, as `Name: value`.

| Key | What it does |
| --- | --- |
| `n` `e` `d` | New, edit or duplicate a request |
| `s` | Send the selected request |
| `Ctrl+R` | Send from the editor. `Enter` does too, in the URL field |
| `x` | Cancel a running request |
| `Enter` | Open the response |
| `h` | Switch the response between body and headers |
| `Ctrl+D` `Delete` | Delete, after asking |
| `/` | Filter by method, URL or status |
| `:` | Run `requests`, `new`, `edit`, `response`, `send` or `quit` |
| `Esc` | Go back, or clear the filter |
| `Ctrl+C` | Quit |

## Build from source

Clone the repository, then use these tasks.

| Task | Description |
| --- | --- |
| `zig build` | Install the binary to `zig-out/bin` |
| `zig build run -- <url>` | Run Magellan |
| `zig build test` | Run the tests |

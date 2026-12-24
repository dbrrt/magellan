<img src="assets/magellan.png" alt="Magellan" width="420">

## Magellan - An API Client For Your Terminal

Magellan provides a terminal UI to call your APIs, in the spirit of Postman and Insomnia.
It keeps every request in one table, with its status, time and size.
You drill into a request to edit it or read its response, the way K9s does for a cluster.

---

[![Zig 0.16.0](https://img.shields.io/badge/zig-0.16.0-f7a41d.svg)](https://ziglang.org/download/)
[![CI](https://img.shields.io/github/actions/workflow/status/dbrrt/magellan/ci.yml?branch=main&label=tests)](https://github.com/dbrrt/magellan/actions/workflows/ci.yml)

---

## Screenshots

1. Requests
      <img src="assets/screen_requests.png" alt="The requests table, with rows colored by status"/>
2. Response
      <img src="assets/screen_response.png" alt="A JSON response, indented"/>
3. Editor
      <img src="assets/screen_edit.png" alt="Editing the method, URL, headers and body of a request"/>
4. Filter
      <img src="assets/screen_filter.png" alt="The requests table filtered by the word orders"/>

---

## Installation

Magellan runs on Linux and macOS. There is no packaged release yet, so build it from source.

---

## Building From Source

Magellan requires Zig 0.16.0.

1. Clone the repo
2. Build and run the executable

      ```shell
      git clone https://github.com/dbrrt/magellan.git
      cd magellan
      zig build -Doptimize=ReleaseSafe && ./zig-out/bin/magellan
      ```

To run the tests, use `zig build test`.

---

## The Command Line

```shell
# Start with an empty table
magellan

# Start with a request ready to send
magellan https://api.github.com/zen

# List all available CLI options
magellan --help
```

---

## Key Bindings

| Action | Command | Comment |
| --- | --- | --- |
| Create a request | `n` | |
| Edit a request | `e` | |
| Duplicate a request | `d` | Opens the copy in the editor |
| Send the selected request | `s` | You can send several at once |
| Send from the editor | `ctrl-r` | `enter` also sends, in the URL field |
| Cancel a running request | `x` | |
| View the response | `enter` | Opens the editor if the request was never sent |
| Switch between body and headers | `h` | In the response view |
| Delete a request | `ctrl-d`, `delete` | Asks first |
| Move to the next field | `tab` | `shift-tab` moves back |
| Move up and down | `↑` `↓`, `k` `j` | `g` and `shift-g` jump to the top and bottom |
| Filter the table | `/`filter⏎ | Matches the method, URL or status |
| Run a command | `:`command⏎ | `requests`, `new`, `edit`, `response`, `send` or `quit`. `tab` completes |
| Go back, or clear the filter | `esc` | |
| Quit | `:quit`, `:q`, `ctrl-c` | |

---

## Entering A Request

* A URL without a scheme uses https, or http on localhost.
* Headers go one per line, as `Name: value`.
* A valid JSON body is sent as `application/json`, unless you set another content type.

---

## Known Issues

* Requests are kept until you quit. They are not saved to disk.
* A redirect is shown as the server sent it. It is not followed.
* Only POST, PUT and PATCH can send a body.
* A response body is cut off after 8 MiB.

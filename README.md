<img src="assets/magellan.png" alt="Magellan" width="420">

## Magellan - An API Client For Your Terminal

Magellan provides a terminal UI to call your APIs, in the spirit of Postman and Insomnia.
It groups your requests into collections and keeps them in one table, with their status, time and size.
You drill into a request to edit it or read its response, the way K9s does for a cluster.

---

[![Zig 0.16.0](https://img.shields.io/badge/zig-0.16.0-f7a41d.svg)](https://ziglang.org/download/)
[![CI](https://img.shields.io/github/actions/workflow/status/dbrrt/magellan/ci.yml?branch=main&label=tests)](https://github.com/dbrrt/magellan/actions/workflows/ci.yml)

---

## Screenshots

1. Requests
      <img src="assets/screen_requests.png" alt="The requests table, with rows colored by status"/>
2. Collections
      <img src="assets/screen_collections.png" alt="The list of collections, with the number of requests in each"/>
3. Response
      <img src="assets/screen_response.png" alt="A JSON response, indented"/>
4. Editor
      <img src="assets/screen_edit.png" alt="Editing the method, URL, headers and body of a request"/>
5. Filter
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
| Move a request to a collection | `m` | Creates the collection if the name is new. `tab` completes |
| Delete a request or collection | `ctrl-d`, `delete` | Asks first |
| Move to the next field | `tab` | `shift-tab` moves back |
| Move up and down | `↑` `↓`, `k` `j` | `g` and `shift-g` jump to the top and bottom |
| Show the collections | `:collections`, `esc` | `esc` works from the requests table |
| Create a collection | `n` | In the collections view |
| Rename a collection | `r` | In the collections view |
| Filter the table | `/`filter⏎ | Matches the method, URL, status or collection |
| Run a command | `:`command⏎ | `collections`, `requests`, `new`, `edit`, `response`, `send` or `quit`. `tab` completes |
| Go back, or clear the filter | `esc` | |
| Quit | `:quit`, `:q`, `ctrl-c` | |

---

## Collections

A collection is a named group of requests. Open one to see only its requests, or open `all` to see everything.

* A new request joins the collection you have open.
* Collections are saved as you go. A request outside a collection is gone when you quit.
* Each collection is one JSON file, in `$XDG_DATA_HOME/magellan/collections` or `~/.local/share/magellan/collections`.
* Headers are saved as you typed them, tokens included. Only your user can read the files, but check them before you share one.
* A file that changed outside Magellan is never overwritten. Restart to load it.

```json
{
  "requests": [
    {
      "method": "GET",
      "url": "https://api.example.com/users",
      "headers": "Accept: application/json",
      "body": ""
    }
  ]
}
```

---

## Entering A Request

* A URL without a scheme uses https, or http on localhost.
* Headers go one per line, as `Name: value`.
* A valid JSON body is sent as `application/json`, unless you set another content type.

---

## Known Issues

* Responses are not saved. They are gone when you quit.
* A redirect is shown as the server sent it. It is not followed.
* Only POST, PUT and PATCH can send a body.
* A response body is cut off after 8 MiB.

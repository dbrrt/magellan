<img src="assets/magellan.png" alt="Magellan" width="420">

## Magellan - An API Client For Your Terminal

[![Zig 0.16.0](https://img.shields.io/badge/zig-0.16.0-f7a41d.svg)](https://ziglang.org/download/)
[![CI](https://img.shields.io/github/actions/workflow/status/dbrrt/magellan/ci.yml?branch=main&label=tests)](https://github.com/dbrrt/magellan/actions/workflows/ci.yml)

Magellan is a terminal UI for calling HTTP, GraphQL and gRPC APIs, in the spirit of Postman and Insomnia.
Your requests sit in one table, grouped into collections. You drill into one to edit it or read its response, the way K9s does for a cluster.

[Website](https://dbrrt.github.io/magellan/) · [Documentation](https://dbrrt.github.io/magellan/docs/)

<img src="assets/screen_requests.png" alt="The requests table, with rows colored by status"/>

<details>
<summary>More screenshots</summary>

<img src="assets/screen_collections.png" alt="The list of collections, with the number of requests in each"/>
<img src="assets/screen_response.png" alt="A JSON response, indented"/>
<img src="assets/screen_edit.png" alt="Editing the method, URL, headers and body of a request"/>
<img src="assets/screen_filter.png" alt="The requests table filtered by the word orders"/>

</details>

## Installation

There is no packaged release yet. Build it from source with Zig 0.16.0:

```shell
git clone https://github.com/dbrrt/magellan.git
cd magellan
zig build -Doptimize=ReleaseSafe
./zig-out/bin/magellan
```

Magellan is tested on Linux. It is meant to work on macOS too, but CI does not cover it.

For development, `just dev` builds and starts it, `just test` runs the tests, and `just` lists the rest.
The website is in `site/` and the documentation in `docs/`, built with [OpenMint](https://github.com/dbrrt/openmint). `just docs` previews it.

## Usage

```shell
magellan                                  # Start the UI
magellan https://api.github.com/zen       # Start with a request ready to send
magellan run my-api --env staging         # Send a whole collection, without the UI
magellan import path/to/collection        # Copy a Bruno collection
magellan --help
```

Click a field or a pane to go to it, and scroll with the wheel. Most terminals select text while you hold `shift`.

Each view lists its keys on screen. These are the ones to start with:

| Key | Action |
| --- | --- |
| `n`, `e`, `d` | Create, edit or duplicate a request |
| `s`, `x` | Send or cancel. Several requests can run at once |
| `ctrl-r` | Send from the editor |
| `enter` | View the response |
| `a` | Set up authentication (`ctrl-t` in the editor) |
| `m` | Move a request to a collection, new or existing |
| `v` | Show the environments |
| `/` | Filter the requests, or search a response |
| `:` | Run a command, such as `:collections` or `:quit`. `tab` completes |
| `esc` | Go back. From the requests, this shows the collections |

In the response view, `h` switches between body and headers, `w` saves the body to a file and `f` follows a redirect. `[` and `]` go to earlier responses and back, and `p` and `shift-p` through the parts of a long body.

## Collections

Collections are saved as you go, one JSON file each, in `$XDG_DATA_HOME/magellan/collections` or `~/.local/share/magellan/collections`. A new request joins the collection you have open. **A request outside a collection is gone when you quit.**

* Headers and credentials are saved as you typed them, so check a file before you share it. Variables keep tokens out of it.
* A file that changed outside Magellan is never overwritten. Restart to load it.
* The last responses to each request are saved as they arrive, in `magellan/responses`.

Only your user can read these files, but nothing is encrypted.

### Importing From Bruno

`magellan import <folder>` copies a [Bruno](https://www.usebruno.com) collection of `.bru` files and its environments. Bruno's files are only read.

* Bruno does not write secrets to its files, so fill them in afterwards, or pass `--var name=value`.
* `--env staging` fills in the values of one environment instead of copying them all.
* Scripts, tests, file uploads and Bruno's newer YAML collections are not supported, nor is authentication other than bearer, basic, API keys and AWS signatures.

## Environments

An environment is a named set of variables, one `name = value` per line. Write `{{base_url}}/users` in a request, and the same collection works for staging and production.

* Variables work in every field, and can use other variables.
* A request is not sent while a variable has no value, except in the body, where it is sent as typed.
* Values are inserted as they are, so quote and escape them yourself in JSON.

## Running A Collection From A Script

`magellan run` sends the requests one after the other. It exits with 1 if any of them fails or has a status of 400 or higher.

```
$ magellan run my-api --env staging --var token=$TOKEN
ok    200     41ms  GET      List users
FAIL  500    112ms  POST     Create a user

1 of 2 succeeded.
```

* Name a request, or give its URL, to send only that one and get its body on standard output: `magellan run my-api "List users" | jq .`
* The environment you use in the UI is not picked up, so name one with `--env`.
* Redirects are not followed, and count as a success.
* There is no time limit. Use `timeout` if a server may never answer.

## Requests

A URL without a scheme uses https, or http on localhost. Headers go one per line, as `Name: value`. A valid JSON body is sent as `application/json`, unless you set another content type.

**Authentication** can be a bearer token, basic, an API key in a header or the URL, or an AWS signature (version 4), which also works for S3-compatible storage but not for gRPC. `ctrl-o` shows the secret.

**Redirects** are shown as the server sent them, and followed when you press `f`. Credentials and custom headers are not sent along to another host, port or scheme, and an AWS signature never is.

### GraphQL

Pick `GRAPHQL` as the method. On a screen of at least 100 columns, the query, its variables and the response are shown together, as in GraphiQL. `ctrl-r` sends without leaving the query, and `ctrl-x` cancels.

* **Suggestions** appear as you type fields, arguments, values, types and variables. `tab` takes one, the arrow keys choose another, and `ctrl-space` or `ctrl-n` asks for them anywhere. In an empty query that includes the fields, and picking one adds the braces.
* **Mistakes** are underlined before you send, with the reason below the query. They never keep you from sending.
* **Docs** open with `ctrl-g`, on the field at the cursor. `enter` goes into a field or type, `esc` goes back and `/` searches. `i` writes the selected field into the query, with the arguments it needs.

All three use the server's schema. Magellan asks for it when you enter the query, with your headers and credentials, and again if those or the URL change. Press `r` in the docs to reload it. A server that does not share its schema still works, but then only the syntax is checked.

* Leave the query empty to see the whole schema as text.
* If the query holds several operations, name the one to send in the operation field.
* A response with errors is shown in red, even when its status is 200.
* A subscription runs until the server ends it or you stop it, and then shows its events. It uses a WebSocket, with the `graphql-transport-ws` protocol or the older `subscriptions-transport-ws`. A server without one is asked for server-sent events, and an `Accept: text/event-stream` header asks for them right away.
* Over a WebSocket, the headers are also sent in the first message, where many servers look for credentials.

### gRPC

Pick `GRPC` as the method, and write the address as `host:port/package.Service/Method`. The message is JSON, or a list of messages for a method that takes a stream.

* Leave out the method to see the service with its message types, or give only the host to see every service.
* Message types come from the server's [reflection](https://grpc.io/docs/guides/reflection/). Without it, enter the path of a `.proto` file. Imports are looked up in its folder and every folder above.
* Start the address with `http://` for a server without TLS, unless it is on localhost.
* A streamed response is shown once it is complete. If it never ends, set a `grpc-timeout` header, such as `5S`, to see what arrived in that time.
* To compress what you send, set a `grpc-encoding` header to `gzip`, `deflate` or `snappy`.

## Known Issues

* A request keeps its last 10 responses, up to 8 MiB each and 64 MiB per collection. If Magellan is killed instead of quit, those of the last few seconds are lost.
* gRPC messages can be received with zstd, but not sent with it.
* Responses are held in memory. A body is cut off after 256 MiB, unless you start Magellan with a higher `--max-body`, in MiB.
* A body over 8 MiB is shown in parts and not indented.

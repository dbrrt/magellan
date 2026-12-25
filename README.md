<img src="assets/magellan.png" alt="Magellan" width="420">

## Magellan - An API Client For Your Terminal

Magellan provides a terminal UI to call your APIs, in the spirit of Postman and Insomnia.
It speaks HTTP, GraphQL and gRPC.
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

With [just](https://just.systems) installed, `just dev` builds and starts Magellan, and `just test` runs the tests. Run `just` to list every task.

---

## The Command Line

```shell
# Start with an empty table
magellan

# Start with a request ready to send
magellan https://api.github.com/zen

# Copy a Bruno collection and its environments into Magellan
magellan import path/to/collection

# Send every request of a collection, without the UI
magellan run my-api --env staging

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
| Set up authentication | `a` | `ctrl-t` in the editor |
| Send the selected request | `s` | You can send several at once |
| Send from the editor | `ctrl-r` | `enter` also sends, in the URL field |
| Cancel a running request | `x` | Stops a subscription and shows its events |
| View the response | `enter` | Opens the editor if the request was never sent |
| Switch between body and headers | `h` | In the response view |
| Search a response | `/`text⏎ | `n` and `shift-n` jump to the next and previous match. `esc` ends the search |
| Save a response body to a file | `w` | In the response view. An existing file is never replaced |
| Follow a redirect | `f` | In the response view |
| Move a request to a collection | `m` | Creates the collection if the name is new. `tab` completes |
| Name a request | `r` | Leave it empty to remove the name |
| Delete a request, collection or environment | `ctrl-d`, `delete` | Asks first |
| Move to the next field | `tab` | `shift-tab` moves back |
| Move up and down | `↑` `↓`, `k` `j` | `g` and `shift-g` jump to the top and bottom |
| Show the collections | `:collections`, `esc` | `esc` works from the requests table |
| Create a collection | `n` | In the collections view |
| Rename a collection | `r` | In the collections view |
| Show the environments | `v`, `:environments` | `enter` uses one, `n` creates, `e` edits, `r` renames |
| Filter the table | `/`filter⏎ | Matches the method, URL, name, status or collection |
| Run a command | `:`command⏎ | `collections`, `requests`, `new`, `edit`, `environments`, `auth`, `response`, `send` or `quit`. `tab` completes |
| Go back, or clear the filter | `esc` | |
| Quit | `:quit`, `:q`, `ctrl-c` | |

---

## Collections

A collection is a named group of requests. Open one to see only its requests, or open `all` to see everything.

* A new request joins the collection you have open.
* Collections are saved as you go. A request outside a collection is gone when you quit.
* Each collection is one JSON file, in `$XDG_DATA_HOME/magellan/collections` or `~/.local/share/magellan/collections`.
* Headers and credentials are saved as you typed them, tokens included. Only your user can read the files, but check them before you share one.
* A file that changed outside Magellan is never overwritten. Restart to load it.
* The last response to each request is written when you quit and is there again after a restart, unless it is over 8 MiB. Responses go into `magellan/responses`, next to the collections, so they are not in the file you share. They are not encrypted, and only your user can read them.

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

### Importing From Bruno

`magellan import <folder>` copies a [Bruno](https://www.usebruno.com) collection of `.bru` files into a new Magellan collection. Bruno's files are only read, and later changes to them are not picked up.

* Each Bruno environment becomes a Magellan environment, named after the collection. Fill in the secrets there, because Bruno does not write them to its files. An environment that already exists is left as it is.
* Variables that no environment sets are replaced by their value. Those without a value are listed and left in place.
* `--env staging` fills in one environment instead of copying them all, and `--var name=value` sets a variable yourself.
* Headers, variables and authentication set on a folder or the collection are written into each request.
* Scripts, tests, file uploads, and authentication other than bearer, basic, API keys and AWS signatures are not imported.
* Bruno's newer YAML collections are not supported yet.

---

## Environments

An environment is a named set of variables. Write `{{base_url}}/users` in a request, and the environment in use says what `base_url` is. The same collection then works for staging and production.

* Press `v` to pick one. Its name is shown above the requests, and it is still in use after a restart.
* Variables go one per line, as `name = value`. A value can use other variables.
* They work in every field of a request. A request is not sent while its URL, headers, authentication or `.proto` file has a variable without a value. In a body, such a variable is sent as typed.
* Values are inserted as they are, so quote and escape them yourself in JSON.
* Environments are saved next to the collections, in `magellan/environments`. Tokens kept there stay out of the collection files. They are not encrypted, and the editor shows them.

---

## Running A Collection From A Script

`magellan run <collection>` sends the saved requests one after the other and reports on each. It exits with 1 if any of them fails, or has a status of 400 or higher, so you can use it in CI.

```
$ magellan run my-api --env staging --var token=$TOKEN
ok    200     41ms  GET      List users
FAIL  500    112ms  POST     Create a user

1 of 2 succeeded.
```

* Add the name of a request, or its URL as it is saved, to send only that one. Its body goes to standard output and the report to standard error: `magellan run my-api "List users" | jq .`
* The environment you use in the UI is not picked up. Name one with `--env`, or requests with variables fail.
* `--var name=value` sets a variable, also over one in the environment.
* Redirects are not followed, and count as a success.
* There is no time limit, so a server that never answers, or a subscription that never ends, holds up the run. Use `timeout` if that matters.

---

## Entering A Request

* A URL without a scheme uses https, or http on localhost.
* Headers go one per line, as `Name: value`.
* A valid JSON body is sent as `application/json`, unless you set another content type.
* Every method but HEAD can have a body. Some servers refuse one with a GET, so clear it if you change the method.

### Redirects

A redirect is shown as the server sent it. Press `f` in the response view to follow it. The request itself does not change, so `s` sends the original again.

* The method and body are kept for 307 and 308. A 303, and a 301 or 302 after a POST, continue as a GET.
* If the redirect leads to another host, port or scheme, your headers and credentials are not sent along. Only `Accept`, `Accept-Language`, `User-Agent`, `Accept-Encoding` and what describes the body are.
* A redirect never carries an AWS signature, because it is only valid for the first URL.
* A GraphQL query is sent again as it was, also for a 301 or 302. Only a 303 continues as a GET.
* To follow the redirect of an earlier session, send the request again first.

### Authentication

Press `a` on a request, or `ctrl-t` in the editor, to set a bearer token, a user name and password, an API key sent in a header or in the URL, or an AWS signature.

* `←` and `→` change the type, `tab` moves between the fields and `enter` saves. Pick `None` to remove it.
* The secret is hidden. `ctrl-o` shows it.
* An AWS signature (version 4) needs the keys, a region and a service, such as `s3`. It also works for S3-compatible storage. gRPC calls cannot have one.
* Setting the same header by hand as well is an error, so it is always clear which one is sent.

### GraphQL

Pick `GRAPHQL` as the method. The editor then has a field for the query and one for its variables, a JSON object.

* Leave the query empty to see the server's schema.
* If the query holds several operations, enter the name of the one to send in the operation field.
* A response with errors is shown in red, even when its status is 200.
* A subscription runs over WebSocket until the server ends it or you press `x`. You then see the list of its events.
* The headers of a subscription are also sent in its first message, because many servers look for the credentials there.

### gRPC

Pick `GRPC` as the method, and write the address as `host:port/package.Service/Method`. The message is JSON.

* Leave out the method to see the service with its message types, or give only the host to see every service.
* Magellan reads the message types from the server, if it offers [reflection](https://grpc.io/docs/guides/reflection/). For other servers, enter the path of a `.proto` file.
* Imports are looked up in the folder of that file and in every folder above it.
* A method that takes a stream accepts a list of messages. A streamed response is shown as a list, once it is complete.
* Compressed responses are unpacked. To compress what you send as well, set a `grpc-encoding` header to `gzip` or `deflate`.
* For a stream that never ends, set a `grpc-timeout` header, such as `5S`. You then see what arrived in that time.
* Like any URL, an address without a scheme uses TLS unless it is on localhost. Start it with `http://` for a server without TLS.

---

## Known Issues

* Only the last response of a request is kept, and only for requests in a collection. If Magellan is killed instead of quit, the responses since the last start are lost.
* Subscriptions need a server that speaks `graphql-transport-ws` over WebSocket. The older `subscriptions-transport-ws` and server-sent events are not supported.
* gRPC messages can be compressed with gzip and deflate only.
* A response body is cut off after 256 MiB, and the response view shows the first 8 MiB of it.

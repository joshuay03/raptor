## [Unreleased]

## [0.29.6] - 2027-01-02

- Load native extensions from the Ruby load path
- Reject HTTP/1 request targets containing fragments
- Return an error response when preparing an HTTP/1 response body fails
- Close HTTP/1 connections when a partial hijack callback raises
- Handle `100-continue` in repeated and comma-separated `Expect` headers
- Reject informational statuses as final HTTP/1 responses except for protocol upgrades

## [0.29.5] - 2027-01-01

- Preserve partial HTTP/1 requests when handing connections to the reactor

## [0.29.4] - 2026-12-14

- Spool large uploads while receiving request bodies
- Set `SERVER_PORT` from the receiving connection

## [0.29.3] - 2026-12-12

- Batch small HTTP/2 array responses
- Avoid redundant readiness checks for HTTP/1 keep-alive reads

## [0.29.2] - 2026-12-11

- Validate protocol upgrades before handing over HTTP/1 connections
- Suppress response bodies for status 205
- Ignore `Content_Type` request header aliases
- Reject HTTP/1.0 requests with `Transfer-Encoding`

## [0.29.1] - 2026-12-11

- Correct HTTP/1 CONNECT response framing and connection handling
- Validate HTTP/1 request targets, authorities and versions
- Correct HTTP/1 response framing
- Validate HTTP/1 request syntax and chunk metadata
- Add missing `Date` headers to Rack responses

## [0.29.0] - 2026-11-25

- Share `worker_drain_timeout` across request draining phases
- Close inherited control sockets in workers

## [0.28.0] - 2026-11-25

- Publish stats files atomically
- Add configurable error responses
- Add bundled `statsd` plugin
- Add seed-side fork lifecycle hooks
- Add live worker statistics and `after_worker_boot` hooks

## [0.27.0] - 2026-11-10

- Support master-owned Rack listeners across worker forks
- Add `after_worker_exit` hooks
- Add `after_worker_drain` hooks

## [0.26.0] - 2026-11-10

- Add in-process Rack serving

## [0.25.0] - 2026-11-08

- Use `io-event` for reactor I/O readiness

## [0.24.0] - 2026-11-08

- Enforce request body limits on HTTP/2 streams
- Notify systemd only after every current worker boots
- Prefer enumerable Rack bodies over callable streaming
- Reject empty request lengths and unsupported transfer codings
- Preserve `Version` request headers in the Rack environment
- Trim optional leading tabs from HTTP/1 header values
- Honour HTTP/1 `Connection` token lists
- Complete worker boot hooks before starting request handling
- Close HTTP/2 response bodies when writing fails
- Bound HTTP/1 chunk size lines and trailers
- Validate HTTP/1 chunk payload delimiters
- Preserve request header identity during Rack normalization
- Add plugins

## [0.23.0] - 2026-10-18

- Route connections through BPF dispatch on every TCP bind
- Reject non-integer `RAPTOR_WORKERS` and `RAPTOR_THREADS` in the Rackup handler
- Replace config file binds with `--bind` addresses instead of adding to them
- Stop BPF dispatch from routing connections to workers that stopped accepting
- Restart workers forked by the seed when they exit
- Keep draining HTTP/2 connections when another attaches during shutdown
- Close HTTP/1.1 connections on the reactor thread when a detached body fails to open
- Apply HTTP/2 initial window changes to responses waiting for flow control
- Default `SERVER_NAME` for HTTP/2 requests without a host name
- Join repeated HTTP/2 request headers instead of keeping only the last
- Ignore HTTP/2 `DATA` frames for streams that already closed
- Credit each HTTP/2 stream window for the data that stream receives
- Strip padding from HTTP/2 `DATA` and `HEADERS` frames
- Encode and decode long HTTP/2 header strings without overflowing the stack
- Limit HTTP/2 request header lists to 112 KiB
- Reject HTTP/2 frames larger than the maximum frame size
- Send `GOAWAY` when an HTTP/2 frame fails to decode
- Keep pipelined HTTP/1.1 requests out of the previous request's body
- Process chunked requests on kept-alive HTTP/1.1 connections without waiting for more data
- Validate request framing on kept-alive HTTP/1.1 connections
- Reject `Content-Length` values that overflow 64 bits
- Resume idle HTTP/1.1 keep-alive connections on application threads
- Defer accepting TCP connections until the client sends data
- Accept connections the BPF program cannot route to a worker
- Count connections waiting in accept queues towards BPF worker load
- Scale accept backpressure with the thread pool and yield at capacity
- Raise `Http2ParserError` for malformed HPACK Huffman data

## [0.22.3] - 2026-10-04

- Keep workers accepting connections when clients reset during accept
- Close reset client connections without logging backtraces

## [0.22.2] - 2026-10-03

- Load `Raptor::DetachedBody` with `require "raptor"`

## [0.22.1] - 2026-10-03

- Stop waiting for more HTTP/2 frames on the collector thread
- Run `DetachedBody#on_open` callbacks on the request thread
- Attach detached response bodies without polling

## [0.22.0] - 2026-10-03

- Add detached HTTP/1.1 response bodies
- Add detached HTTP/2 response bodies
- Move HTTP/2 writes to the reactor

## [0.21.0] - 2026-09-27

- Add HTTP/2 keepalive
- Support HTTP/2 response trailers
- Gracefully drain HTTP/2 connections
- Support cleartext HTTP/2 bindings
- Accept HTTP/2 request trailers
- Propagate HTTP/2 stream cancellation to response bodies
- Support Rack response lifecycle over HTTP/2
- Support Rack streaming bodies over HTTP/2
- Stream HTTP/2 response bodies incrementally
- Suppress HTTP/2 response bodies when required

## [0.20.2] - 2026-09-26

- Close idle connections before reforking workers

## [0.20.1] - 2026-09-26

- Pass worker lifecycle settings through the Rackup handler

## [0.20.0] - 2026-08-30

- Close connected control socket clients during shutdown
- Skip TCP corking when `writev(2)` emits a response in one call
- Return idle HTTP/1.1 keep-alive connections to the reactor without waiting
- Increase HTTP/1.1 keep-alive request limit
- Expose cluster stats over a control socket
- Pass worker indexes to lifecycle hooks
- Add worker and thread environment variables
- Make worker CPU affinity opt-in
- Clean request-local state between requests

## [0.19.0] - 2026-08-29

- Skip HTTP/2 Ractor pools without SSL bindings
- Default to adaptive application thread scaling

## [0.18.0] - 2026-08-29

- Add adaptive application thread scaling with `max_threads`

## [0.17.0] - 2026-08-29

- Reserve BPF-routed connections before accept
- Skip unnecessary HTTP/1.1 response work
- Assemble HTTP/2 response headers in C
- Emit HTTP/1.1 response headers and chunked bodies in C
- Decode chunked request bodies in C

## [0.16.1] - 2026-08-23

- Drop the stale `Ractors=NUM` option from the Rackup handler

## [0.16.0] - 2026-08-22

- Parse HTTP/2 requests in a dedicated ractor pool
- Parse the first HTTP/2 frame batch inline on accept
- Nest the `ractors` config under `http1` and `http2`

## [0.15.1] - 2026-08-16

- Regenerate the server RBS signatures

## [0.15.0] - 2026-08-16

- Yield between accepts when the thread pool queue exceeds the pool size
- Default the worker count to the cgroup-aware available processor count

## [0.14.0] - 2026-08-09

- Cap eager HTTP/2 frame consumption at thread pool saturation
- Bundle HTTP/2 frame writes into a single socket write

## [0.13.0] - 2026-07-21

- Tune BPF reuseport routing to spread bursts across near-idle workers

## [0.12.0] - 2026-07-19

- Add `refork_after` and `before_refork` for reforking workers off a warmed source
- Add `before_fork`, `before_worker_boot`, and `before_worker_shutdown` hooks
- Sync `$stdout` and `$stderr` writes so info-level logs flush immediately
- Break reuseport routing ties by 4-tuple hash instead of a random draw

## [0.11.0] - 2026-07-12

- Yield subsequent HTTP/1.1 keep-alive requests to the thread pool only under saturation
- Reuse a per-thread HTTP/1.1 parser across requests
- Skip a per-response allocation when formatting response headers
- Reject HTTP/2 streams with malformed pseudo-headers with `RST_STREAM`
- Populate `PATH_INFO` from absolute-form request targets
- Consume the trailer section after the chunked-body terminator
- Reject request headers larger than 112KB with 400
- Reject chunk sizes containing non-hex characters with 400
- Advance the parser's `nread` past the request header terminator
- Detect chunked `Transfer-Encoding` case-insensitively
- Reject HTTP/1.1 requests without a valid `Host` header with 400

## [0.10.0] - 2026-07-07

- Memoize the server port string for the Rack env
- Parse the `Host` header without regex
- Apply `TCP_NODELAY` on the listener rather than each accepted socket
- Buffer chunked body writes up to 512KB before flushing
- Add `QUERY_STRING` to the Rack env template
- Skip intermediate array allocations when formatting response headers
- Intern common HTTP header keys in the parser
- Reuse a Rack env template across HTTP/1.1 requests

## [0.9.0] - 2026-07-07

- Reuse a per-thread response buffer for status lines and headers
- Pin each worker to a distinct CPU when workers fit 1:1
- Batch response header and body writes into a single `writev(2)` syscall
- Close the binder as the last step of graceful shutdown
- Lower the backpressure floor for tighter load balancing on small pools
- Add load-aware `SO_REUSEPORT` routing via an attached BPF program
- Reuse per-thread read buffers across HTTP/1.1 requests
- Preserve the first `--bind` when it equals the default

## [0.8.0] - 2026-07-02

- Add systemd `LISTEN_FDS` socket activation and `sd_notify` lifecycle messages
- Add hot restart on `SIGUSR2`, inheriting listening sockets across the re-exec
- Drop `SIGUSR1` stats logging and move phased restart from `SIGUSR2` to `SIGUSR1`
- Add `chdir` and `environment` for Rack app loading, with fallback to `RAILS_ENV` and `RACK_ENV`
- Add `access_log_file` for Common Log Format access logging, reopened on `SIGHUP`
- Add `stdout_file` and `stderr_file` for redirecting stdout/stderr, reopened on `SIGHUP`
- Add `drain_accept_queue` for dispatching every queued connection on shutdown
- Add `worker_drain_timeout` for force-killing hung app threads during worker shutdown
- Reject `Content-Length` values containing non-digit characters with 400
- Populate `SERVER_SOFTWARE` and `HTTP_VERSION` in the Rack env
- Honour `X-Forwarded-Proto`, `X-Forwarded-Scheme`, and `X-Forwarded-Ssl` from upstream proxies
- Split newline-joined response header values into separate header lines
- Reject excessive chunked framing overhead with 400 (slow-trickle attack guard)
- Reject ambiguous request framing (`Transfer-Encoding` + `Content-Length`, or `chunked` not the final encoding) with 400
- Send `100 Continue` when an HTTP/1.1 client sends `Expect: 100-continue`
- Add new configuration options and split `client:` into protocol-scoped namespaces

## [0.7.0] - 2026-06-12

- Eagerly consume back-to-back HTTP/2 frame batches in the pipeline collector

## [0.6.0] - 2026-06-02

- Raise the backpressure threshold floor so low thread counts don't throttle prematurely

## [0.5.1] - 2026-05-31

- Fix `LoadError` when requiring the native extensions from an installed gem

## [0.5.0] - 2026-05-31

- Apply the default `stats_file` in the Rack handler
- Add `phase` to per-worker stats
- Force-kill workers that fail to exit within `--worker-shutdown-timeout` after shutdown is signalled
- Kill workers that fail to check in within `--worker-timeout` or `--worker-boot-timeout`
- Add `index`, `busy_threads`, and `thread_capacity` to per-worker stats

## [0.4.0] - 2026-05-29

- Load `raptor.rb` or `config/raptor.rb` by default when no config path is supplied
- Honour the peer's HTTP/2 flow-control windows when sending `DATA` frames
- Assemble `HEADERS` across `CONTINUATION` frames
- Validate HTTP/2 stream IDs and emit `GOAWAY` on protocol errors
- Offload TLS handshakes to the thread pool to keep the server thread responsive
- Exit eager keep-alive loops on cluster shutdown
- Apply the write timeout to HTTP/2 frame writes
- Reject HPACK dynamic table size updates larger than 4096 bytes
- Reject malformed HTTP/1.1 requests with a 400 response
- Rescue unexpected errors in the reactor and pipeline collector

## [0.3.0] - 2026-05-25

- Load cluster options from a Ruby config file via `--config`
- Replace workers one at a time on `SIGUSR2` (phased restart)
- Invoke `:on_error` callback with `(env, exception)` when the Rack app raises
- Spool request bodies larger than `--body-spool-threshold` to a tempfile
- Reject HTTP/1.1 requests larger than `--max-body-size` with a 413 response
- Write pidfile via `--pidfile`
- Set `SO_REUSEPORT` on TCP listeners where supported

## [0.2.0] - 2026-05-25

- Add Rack handler for booting via `rackup` or `rails server`
- Replace the HTTP/2 per-connection write mutex with a lock-free writer
- Parse the first HTTP/1.1 request inline on the server thread

## [0.1.0] - 2026-05-22

- Initial release

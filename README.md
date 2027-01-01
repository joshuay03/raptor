# Raptor

Raptor is a high-performance, preloading, pre-forking, multi-threaded Ruby 4+ web server implementing Rack 3.2+, using
io-event for non-blocking I/O and Ractors for parallel HTTP/1.1 and HTTP/2 parsing via native C extensions, which also
implement HPACK compression.

> [!NOTE]
> **Your application does not need to be Ractor-safe.** Ractors handle protocol-level work only; your Rack application
> is invoked on a thread pool, so any thread-safe Rack app (including Rails) works as-is.

Reference documentation is published at <https://joshuay03.github.io/raptor>.

## Installation

Install the gem and add to the application's Gemfile by executing:

```bash
bundle add raptor
```

If bundler is not being used to manage dependencies, install the gem by executing:

```bash
gem install raptor
```

## Usage

```ruby
# hello_world.ru

# frozen_string_literal: true

run proc { |_env| [200, { "content-type" => "text/plain" }, ["Hello, World!"]] }
```

```
> bundle exec raptor -w 10 -t 3 hello_world.ru
[Raptor 39704|Main|Main] Cluster initializing:
[Raptor 39704|Main|Main] ├─ Version: 0.29.5
[Raptor 39704|Main|Main] ├─ Ruby Version: ruby 4.0.9 (2026-10-23 revision 3e93b23afc) +YJIT +PRISM [arm64-darwin25]
[Raptor 39704|Main|Main] ├─ Environment: development
[Raptor 39704|Main|Main] ├─ Master PID: 39704
[Raptor 39704|Main|Main] │  └─ 10 worker processes
[Raptor 39704|Main|Main] │     ├─ 1 server thread
[Raptor 39704|Main|Main] │     ├─ 1 reactor thread
[Raptor 39704|Main|Main] │     ├─ 1 HTTP/1.1 pipeline ractor
[Raptor 39704|Main|Main] │     ├─ 1 pipeline collector thread
[Raptor 39704|Main|Main] │     ├─ 3 worker threads (scaling, no limit)
[Raptor 39704|Main|Main] │     └─ 1 stats thread
[Raptor 39704|Main|Main] └─ Listening on 0.0.0.0:9292
[Raptor 39720|Main|Main] Worker 1 booted
[Raptor 39719|Main|Main] Worker 0 booted
[Raptor 39722|Main|Main] Worker 3 booted
[Raptor 39721|Main|Main] Worker 2 booted
[Raptor 39723|Main|Main] Worker 4 booted
[Raptor 39725|Main|Main] Worker 6 booted
[Raptor 39724|Main|Main] Worker 5 booted
[Raptor 39728|Main|Main] Worker 8 booted
[Raptor 39726|Main|Main] Worker 7 booted
[Raptor 39730|Main|Main] Worker 9 booted
```

```
> curl localhost:9292
Hello, World!%   
```

Also works with `rackup` and `rails server`:

```
> bundle exec rackup -s raptor hello_world.ru
> bundle exec rails server -u raptor
```

Rails apps using `SOLID_QUEUE_IN_PUMA` run jobs through `config/puma.rb`, which Raptor does not load. Run `bin/jobs` as
a separately supervised process or container instead.

### Rails system tests

Use Raptor as Capybara's server without forking, so Rails can share transactional test data with browser requests.
Add this to your system test setup, alongside your browser driver configuration:

```ruby
require "rackup"
require "rackup/handler/raptor"

Capybara.register_server :raptor do |app, port, host|
  Rackup::Handler::Raptor.run(app, Host: host, Port: port, Workers: 0) do |server|
    at_exit { server.shutdown }
  end
end
Capybara.server = :raptor
```

The exit hook shuts the server down before Ruby tears down its background threads.

For other in-process uses, `require "raptor/embedded"` and call `Raptor::Embedded.new(app, host: "127.0.0.1", port: 0)`.
`start` returns when serving is ready, `port` reports the bound port, `shutdown` drains requests and releases resources,
and `join` waits for termination. Call `shutdown` before process exit. The embedded server leaves signal handlers and
process-wide configuration to its caller. Cluster plugins and process lifecycle hooks do not run in this mode.

## Configuration

Raptor reads options from a Ruby config file, environment variables, and command line flags, in increasing order of
precedence. Run `bundle exec raptor --help` for the full flag list.

The config file evaluates to a hash of options. By default Raptor loads `raptor.rb` then `config/raptor.rb` from the
working directory. Pass `-c PATH` to point at a specific file.

```ruby
# raptor.rb

# Every key below is set to its default value; only include the ones you want to override.
{
  binds: ["tcp://0.0.0.0:9292"],
  socket_backlog: 1024,
  drain_accept_queue: false,
  workers: 4, # `Etc.nprocessors`
  threads: 3,
  max_threads: Float::INFINITY, # set to `threads` for a fixed pool
  cpu_affinity: false,
  clean_thread_locals: true,
  clean_fiber_locals: false,
  chdir: nil,
  environment: nil, # falls back to `RAILS_ENV`, then `RACK_ENV`, then `"development"`
  connection: {
    first_data_timeout: 30,
    chunk_data_timeout: 10,
    write_timeout: 5,
    max_body_size: nil,
    body_spool_threshold: 1024 * 1024,
  },
  http1: {
    ractors: nil,
    persistent_data_timeout: 65,
    max_keepalive_requests: 1000,
  },
  http2: {
    ractors: nil,
    max_concurrent_streams: 100,
    keepalive_interval: 10,
    keepalive_timeout: 5,
  },
  worker_boot_timeout: 60,
  worker_timeout: 60,
  worker_drain_timeout: 25,
  worker_shutdown_timeout: 30,
  refork_after: 1000, # `nil` on non-Linux
  before_fork: [],
  after_fork: [],
  before_worker_boot: [],
  after_worker_boot: [],
  before_worker_shutdown: [],
  after_worker_drain: [],
  after_worker_exit: [],
  before_refork: [],
  before_seed_fork: [],
  after_seed_fork: [],
  plugins: [],
  stats_file: "tmp/raptor.json",
  control_url: nil,
  pid_file: nil,
  stdout_file: nil,
  stderr_file: nil,
  access_log_file: nil,
}
```

`RAPTOR_WORKERS`, `RAPTOR_THREADS`, and `RAPTOR_MAX_THREADS` set the corresponding options without a config file.

By default each worker adds threads beyond `threads` only while queued requests are waiting on blocking work such as
database or network calls. It stops adding them once Ruby execution becomes the bottleneck, and the extra threads
retire when the queue is idle. Set `max_threads` to cap this growth, or set it to `threads` for a fixed pool.

## Plugins

Plugins start in the master process and can register lifecycle hooks that run in workers. Use them for metrics
exporters, probes, or other integrations. Enable them in your config with `plugins: [:stats_logger]`.

Raptor loads each name from `raptor/plugin/<name>` on Ruby's load path. A gem can provide that file, or you can require
an application-local plugin before returning the config hash.

```ruby
# lib/raptor/plugin/stats_logger.rb
require "raptor/plugin"

Raptor::Plugin.create(:stats_logger) do
  def start(cluster)
    in_background do
      loop do
        Raptor::Log.info(JSON.generate(cluster.stats_hash))
        sleep 10
      end
    end
  end
end
```

`cluster.options` exposes configuration and lifecycle hooks. `cluster.stats` and `cluster.stats_hash` provide worker
and aggregate statistics. Override `stop` to release plugin resources after workers exit, including during hot restart.
See the [API documentation](https://joshuay03.github.io/raptor/Raptor/Plugin.html) for lifecycle details.

## Bindings

`binds` accepts any combination of these URIs.

- `tcp://host:port` for TCP. `localhost` binds both IPv4 and IPv6 loopback addresses.
- `unix:///path/to/socket` for a Unix domain socket.
- `ssl://host:port?cert=/path/to.crt&key=/path/to.key` for TLS, negotiating HTTP/1.1 or HTTP/2 via ALPN.
- `h2c://host:port` for cleartext HTTP/2.

## Signals

Send to the master process.

| Signal | Effect                                                      |
| ------ | ----------------------------------------------------------- |
| `INT`  | Graceful shutdown                                           |
| `TERM` | Graceful shutdown                                           |
| `HUP`  | Reopen `stdout_file`, `stderr_file`, and `access_log_file`  |
| `USR1` | Phased restart (rolling worker replacement)                 |
| `USR2` | Hot restart (restart master, keeping listening sockets)     |

A phased restart replaces workers one at a time while the master keeps running, picking up application code changes.
A hot restart starts a new master with the original command line and the same listening sockets, picking up changes
to configuration, dependencies, or Raptor itself.

## systemd

Raptor supports socket activation and `sd_notify`, so it works with `Type=notify` units. When the socket unit is
active, Raptor serves the listening sockets systemd passes in place of `binds`. Raptor sends `READY=1` after all
workers have finished booting, including their `before_worker_boot` hooks.

```ini
# /etc/systemd/system/myapp.socket
[Socket]
ListenStream=0.0.0.0:9292

[Install]
WantedBy=sockets.target
```

```ini
# /etc/systemd/system/myapp.service
[Service]
Type=notify
WorkingDirectory=/srv/myapp
ExecStart=/usr/bin/bundle exec raptor
ExecReload=/bin/kill -USR2 $MAINPID
KillMode=mixed
```

## Stats

Workers publish their stats to `stats_file`, which defaults to `tmp/raptor.json`.

```
> bundle exec raptor stats
Master PID: 91348
Worker 0 (phase 0): pid=91350, requests=1234, busy=2/3, backlog=0, booted, last_checkin=10:42:01
Worker 1 (phase 0): pid=91351, requests=1199, busy=1/3, backlog=0, booted, last_checkin=10:42:01
...
```

Set `control_url` to a Unix socket URL such as `unix:///tmp/raptor-control.sock` to serve the same stats over
`GET /stats`.

The bundled `statsd` plugin exports aggregate gauges and a `requests` counter without additional dependencies.
Enable it in your configuration file.

```ruby
{
  plugins: [:statsd],
  statsd: { host: "127.0.0.1", port: 8125, interval: 2, namespace: "raptor", tags: [] }
}
```

Use `socket_path` instead of `host` and `port` for Unix datagrams. Delivery is best effort, based on sampled worker
statistics. The exporter handles worker forks and restart cleanup automatically.

## (Micro) Benchmarks

Raptor 0.29.5 vs Puma 8.2.1 vs Falcon 0.58.0. Each case has 3 fresh-process samples, interleaved in seeded shuffled
rounds. Each sample warms up for 3s and measures for 15s. Metrics are independent medians. ± is (max − min) / 2 /
median, not a confidence interval. Failure counts below each table sum all samples, so a failed run cannot disappear in
a median. Throughput counts successful ordinary requests only.

Comparison columns show each server's change from Raptor's median for the baseline mode. Higher req/s is better. Lower
p95 is better. Falcon's measurements are repeated against each Raptor mode, not rerun.

**IO** interleaves 5–10 sleeps of 0.5–1.5ms with small JSON renders. **CPU** interleaves 3–5 larger JSON renders with
25–50µs sleeps. Both discard the rendered JSON and return a short response. **64 KiB body** sends a prebuilt response to
isolate response transfer. **SSE (native)** uses Raptor's detached body versus blocking Enumerators. **Raptor (enum)**
uses the same blocking body as Puma and Falcon, reusing their existing samples for comparison. The 20 streams are
cluster-wide connections, not guaranteed to be evenly placed. Streams without complete headers after 2s remain connected
and are counted as stalled.

Fixed (3), Scaling (3–16), and the IO-only Fixed (16) control separate tight concurrency, pool growth, and a prestarted
larger pool. Falcon uses unbounded fibers and runs once per workload/protocol. Raptor request-local cleanup, CPU
affinity, and reforking, and Puma's Fiber-per-request mode are disabled. Both threaded servers allow 999 requests per
keep-alive connection.

CPU includes the server master and descendants, including SSE event production, but excludes client CPU and warmup. CPU
ms/req divides that CPU time by successful ordinary requests. Peak aggregate PSS is sampled every 0.5s, proportionally
accounting for shared pages instead of counting them fully in every worker.

### IO over HTTP/1.1

| Server | Mode           | Raptor baseline | req/s        | vs Raptor req/s | p95 ms | vs Raptor p95 | CPU ms/req | PSS MiB |
| ------ | -------------- | --------------- | ------------ | --------------- | ------ | ------------- | ---------- | ------- |
| Raptor | Fixed (3)      | -               | 3.45k ±4.0%  | -               | 41.71  | -             | 2.191      | 326.7   |
| Raptor | Scaling (3–16) | -               | 9.07k ±1.9%  | -               | 19.44  | -             | 0.505      | 317.3   |
| Puma   | Fixed (3)      | Fixed (3)       | 1.70k ±0.4%  | 50.7% lower     | 100.91 | 141.9% higher | 0.751      | 251.4   |
| Puma   | Scaling (3–16) | Scaling (3–16)  | 9.15k ±0.8%  | 0.9% higher     | 19.37  | 0.4% lower    | 0.458      | 316.0   |
| Falcon | Fibers         | Fixed (3)       | 11.33k ±3.1% | 228.4% higher   | 15.18  | 63.6% lower   | 0.435      | 382.2   |
| Falcon | Fibers         | Scaling (3–16)  | 11.33k ±3.1% | 25.0% higher    | 15.18  | 21.9% lower   | 0.435      | 382.2   |

### IO over HTTP/1.1 keep-alive

| Server | Mode           | Raptor baseline | req/s       | vs Raptor req/s | p95 ms | vs Raptor p95 | CPU ms/req | PSS MiB |
| ------ | -------------- | --------------- | ----------- | --------------- | ------ | ------------- | ---------- | ------- |
| Raptor | Fixed (3)      | -               | 3.46k ±4.1% | -               | 32.63  | -             | 2.211      | 343.8   |
| Raptor | Scaling (3–16) | -               | 8.50k ±0.3% | -               | 21.14  | -             | 0.473      | 339.5   |
| Raptor | Fixed (16)     | -               | 8.47k ±1.9% | -               | 21.17  | -             | 0.473      | 334.0   |
| Puma   | Fixed (3)      | Fixed (3)       | 1.72k ±1.1% | 50.1% lower     | 88.11  | 170.1% higher | 0.747      | 258.4   |
| Puma   | Scaling (3–16) | Scaling (3–16)  | 8.36k ±1.3% | 1.7% lower      | 21.68  | 2.6% higher   | 0.441      | 288.3   |
| Puma   | Fixed (16)     | Fixed (16)      | 8.45k ±0.6% | 0.3% lower      | 21.39  | 1.0% higher   | 0.420      | 282.5   |
| Falcon | Fibers         | Fixed (3)       | 9.03k ±1.4% | 161.4% higher   | 20.94  | 35.8% lower   | 0.381      | 311.5   |
| Falcon | Fibers         | Scaling (3–16)  | 9.03k ±1.4% | 6.2% higher     | 20.94  | 0.9% lower    | 0.381      | 311.5   |
| Falcon | Fibers         | Fixed (16)      | 9.03k ±1.4% | 6.6% higher     | 20.94  | 1.0% lower    | 0.381      | 311.5   |

### IO over HTTP/2

| Server | Mode           | Raptor baseline | req/s       | vs Raptor req/s | p95 ms | vs Raptor p95 | CPU ms/req | PSS MiB |
| ------ | -------------- | --------------- | ----------- | --------------- | ------ | ------------- | ---------- | ------- |
| Raptor | Fixed (3)      | -               | 1.80k ±4.8% | -               | 116.70 | -             | 0.653      | 417.4   |
| Raptor | Scaling (3–16) | -               | 7.17k ±6.4% | -               | 29.46  | -             | 0.590      | 582.2   |
| Falcon | Fibers         | Fixed (3)       | 9.21k ±0.5% | 411.4% higher   | 21.36  | 81.7% lower   | 0.432      | 451.5   |
| Falcon | Fibers         | Scaling (3–16)  | 9.21k ±0.5% | 28.5% higher    | 21.36  | 27.5% lower   | 0.432      | 451.5   |

### CPU over HTTP/1.1

| Server | Mode           | Raptor baseline | req/s       | vs Raptor req/s | p95 ms | vs Raptor p95 | CPU ms/req | PSS MiB |
| ------ | -------------- | --------------- | ----------- | --------------- | ------ | ------------- | ---------- | ------- |
| Raptor | Fixed (3)      | -               | 3.02k ±9.6% | -               | 59.06  | -             | 2.340      | 553.7   |
| Raptor | Scaling (3–16) | -               | 2.78k ±3.1% | -               | 63.68  | -             | 2.458      | 558.1   |
| Puma   | Fixed (3)      | Fixed (3)       | 3.15k ±1.2% | 4.4% higher     | 54.31  | 8.0% lower    | 2.293      | 404.9   |
| Puma   | Scaling (3–16) | Scaling (3–16)  | 3.12k ±3.1% | 12.1% higher    | 47.42  | 25.5% lower   | 2.135      | 383.8   |
| Falcon | Fibers         | Fixed (3)       | 3.70k ±4.9% | 22.5% higher    | 44.16  | 25.2% lower   | 2.281      | 361.8   |
| Falcon | Fibers         | Scaling (3–16)  | 3.70k ±4.9% | 33.2% higher    | 44.16  | 30.6% lower   | 2.281      | 361.8   |

### CPU over HTTP/1.1 keep-alive

| Server | Mode           | Raptor baseline | req/s       | vs Raptor req/s | p95 ms | vs Raptor p95 | CPU ms/req | PSS MiB |
| ------ | -------------- | --------------- | ----------- | --------------- | ------ | ------------- | ---------- | ------- |
| Raptor | Fixed (3)      | -               | 2.88k ±5.3% | -               | 48.87  | -             | 2.475      | 454.0   |
| Raptor | Scaling (3–16) | -               | 3.02k ±1.1% | -               | 45.99  | -             | 2.343      | 475.2   |
| Puma   | Fixed (3)      | Fixed (3)       | 3.16k ±7.6% | 9.6% higher     | 53.92  | 10.3% higher  | 2.346      | 380.7   |
| Puma   | Scaling (3–16) | Scaling (3–16)  | 2.93k ±1.3% | 3.0% lower      | 60.32  | 31.2% higher  | 2.217      | 438.7   |
| Falcon | Fibers         | Fixed (3)       | 3.59k ±0.7% | 24.6% higher    | 62.43  | 27.8% higher  | 2.398      | 528.0   |
| Falcon | Fibers         | Scaling (3–16)  | 3.59k ±0.7% | 19.0% higher    | 62.43  | 35.7% higher  | 2.398      | 528.0   |

### CPU over HTTP/2

| Server | Mode           | Raptor baseline | req/s       | vs Raptor req/s | p95 ms | vs Raptor p95 | CPU ms/req | PSS MiB |
| ------ | -------------- | --------------- | ----------- | --------------- | ------ | ------------- | ---------- | ------- |
| Raptor | Fixed (3)      | -               | 3.05k ±0.6% | -               | 70.68  | -             | 2.312      | 541.0   |
| Raptor | Scaling (3–16) | -               | 2.95k ±0.7% | -               | 64.43  | -             | 2.380      | 571.9   |
| Falcon | Fibers         | Fixed (3)       | 2.75k ±7.3% | 9.9% lower      | 132.08 | 86.9% higher  | 2.227      | 509.7   |
| Falcon | Fibers         | Scaling (3–16)  | 2.75k ±7.3% | 6.8% lower      | 132.08 | 105.0% higher | 2.227      | 509.7   |

### 64 KiB body over HTTP/1.1 keep-alive

| Server | Mode           | Raptor baseline | req/s         | vs Raptor req/s | p95 ms | vs Raptor p95 | CPU ms/req | PSS MiB |
| ------ | -------------- | --------------- | ------------- | --------------- | ------ | ------------- | ---------- | ------- |
| Raptor | Scaling (3–16) | -               | 80.71k ±2.9%  | -               | 3.27   | -             | 0.058      | 473.1   |
| Puma   | Scaling (3–16) | Scaling (3–16)  | 76.97k ±3.9%  | 4.6% lower      | 3.76   | 15.1% higher  | 0.055      | 1291.8  |
| Falcon | Fibers         | Scaling (3–16)  | 105.44k ±4.7% | 30.6% higher    | 3.66   | 12.0% higher  | 0.051      | 366.7   |

### IO + SSE (native) over HTTP/1.1 keep-alive

| Server        | Mode           | Raptor baseline | req/s       | vs Raptor req/s | p95 ms | vs Raptor p95 | CPU ms/req | PSS MiB |
| ------------- | -------------- | --------------- | ----------- | --------------- | ------ | ------------- | ---------- | ------- |
| Raptor        | Fixed (3)      | -               | 3.47k ±0.3% | -               | 31.67  | -             | 2.215      | 346.0   |
| Raptor        | Scaling (3–16) | -               | 8.48k ±1.7% | -               | 21.29  | -             | 0.478      | 342.9   |
| Puma          | Fixed (3)      | Fixed (3)       | 0.44k ±8.5% | 87.2% lower     | 298.73 | 843.4% higher | 1.293      | 244.8   |
| Puma          | Scaling (3–16) | Scaling (3–16)  | 8.24k ±2.2% | 2.8% lower      | 22.03  | 3.5% higher   | 0.427      | 284.4   |
| Falcon        | Fibers         | Fixed (3)       | 8.81k ±1.2% | 154.3% higher   | 21.73  | 31.4% lower   | 0.377      | 301.7   |
| Falcon        | Fibers         | Scaling (3–16)  | 8.81k ±1.2% | 4.0% higher     | 21.73  | 2.1% higher   | 0.377      | 301.7   |
| Raptor (enum) | Fixed (3)      | -               | 0.88k ±0.8% | -               | 57.43  | -             | 8.064      | 306.5   |

Puma, Fixed (3) had 34 timeouts, 1 stalled stream across all samples.

Raptor (enum), Fixed (3) had 35 timeouts across all samples.

> ruby 4.2.0dev (2026-12-31T15:40:01Z HEAD d9dcaa1b2f) +YJIT +PRISM [aarch64-linux]
> 10 workers, 120 HTTP/1.1 client connections, 40 HTTP/2 connections × 3 streams.

Run [bin/benchmark](bin/benchmark) to reproduce.

## Development

After checking out the repo, run `bin/setup` to install dependencies. Then, run `bundle exec rake` to compile native
extensions and run the tests. You can also run `bin/console` for an interactive prompt that will allow you to
experiment.

On macOS (or any non-Linux host), `bin/dev` builds and drops you into a Docker image with Ruby and the required Linux
toolchain preinstalled, mounting the repo at `/workspace`. Run `bin/dev` for an interactive shell, or
`bin/dev <command>` for one-off commands like `bin/dev bundle exec rake` or `bin/dev bin/benchmark`.

## Contributing

Bug reports and pull requests are welcome on GitHub at https://github.com/joshuay03/raptor. This project is intended to
be a safe, welcoming space for collaboration, and contributors are expected to adhere to the
[code of conduct](https://github.com/joshuay03/raptor/blob/main/CODE_OF_CONDUCT.md).

## License

The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT).

## Code of Conduct

Everyone interacting in the Raptor project's codebases, issue trackers, chat rooms and mailing lists is expected to
follow the [code of conduct](https://github.com/joshuay03/raptor/blob/main/CODE_OF_CONDUCT.md).

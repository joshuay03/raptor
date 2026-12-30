# frozen_string_literal: true

require "test_helper"

require "json"
require "tmpdir"

require "raptor/embedded"

module Raptor
  class TestIntegrationCluster < IntegrationTestCase
    parallelize_me!

    def test_environment_option_sets_internal_environment
      @options[:environment] = "production"

      cluster = without_output { Cluster.new(@options) }

      assert_equal "production", cluster.instance_variable_get(:@environment)
    ensure
      cluster&.instance_variable_get(:@binder)&.close
    end

    def test_environment_falls_back_to_rails_env_then_rack_env_then_development
      assert_equal "development", environment_in_subprocess(rack_env: nil,        rails_env: nil)
      assert_equal "rack_only",   environment_in_subprocess(rack_env: "rack_only", rails_env: nil)
      assert_equal "rails_wins",  environment_in_subprocess(rack_env: "rack_only", rails_env: "rails_wins")
    end

    def test_chdir_option_changes_working_directory
      original_pwd = Dir.pwd
      target = File.realpath("/tmp")

      @options[:chdir] = target

      with_server("cwd.ru") do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal 200, response.code.to_i
        assert_equal target, response.body
      end
    ensure
      Dir.chdir(original_pwd) if original_pwd
    end

    def test_plaintext_worker_does_not_start_http2_ractors
      @options[:http1] = @options[:http1].merge(ractors: 1)
      @options[:http2] = @options[:http2].merge(ractors: 1)
      @options[:app] = ->(_env) { [200, { "content-type" => "text/plain" }, [Ractor.count.to_s]] }

      with_server do |uri|
        response = Net::HTTP.get_response(uri)

        assert_equal 200, response.code.to_i
        assert_equal "2", response.body
      end
    end

    def test_pid_file_written_and_removed
      pid_path = "/tmp/raptor_test_pid_#{Process.pid}.pid"
      File.delete(pid_path) rescue nil
      @options[:pid_file] = pid_path

      with_server do
        wait_until { File.exist?(pid_path) }

        assert_match(/\A\d+\z/, File.read(pid_path))
      end

      refute_path_exists pid_path
    ensure
      File.delete(pid_path) rescue nil
    end

    def test_stats_file_publishes_complete_snapshots
      stats_path = "/tmp/raptor_test_stats_#{Process.pid}.json"
      File.delete(stats_path) rescue nil
      File.write(stats_path, JSON.generate(workers: [{ booted: false }]), perm: 0o640)
      @options[:stats_file] = stats_path

      with_server do
        data = wait_until do
          next unless File.exist?(stats_path)

          stats = JSON.parse(File.read(stats_path), symbolize_names: true)
          stats if stats[:workers].first[:booted]
        end

        assert_operator data[:master_pid], :>, 0
        assert_equal 1, data[:workers].length
        assert data[:workers].first[:booted]

        File.open(stats_path) do |snapshot|
          published = snapshot.read
          previous = JSON.parse(published, symbolize_names: true)
          wait_until do
            current = JSON.parse(File.read(stats_path), symbolize_names: true)
            current[:workers].first[:last_checkin] > previous[:workers].first[:last_checkin]
          end

          snapshot.rewind
          assert_equal published, snapshot.read
          assert_equal 0o640, File.stat(stats_path).mode & 0o777
        end
      end
    ensure
      File.delete(stats_path) rescue nil
    end

    def test_stats_populated_after_requests
      cluster = without_output { Cluster.new(@options) }
      server_port = cluster.instance_variable_get(:@server_port)
      cluster_pid = fork { without_output { cluster.run } }
      cluster.instance_variable_get(:@binder).close

      wait_for_server(server_port)

      uri = URI("http://127.0.0.1:#{server_port}/")
      3.times { Net::HTTP.get_response(uri) }

      stats = wait_until do
        current = cluster.stats
        current if current.first&.dig(:requests).to_i >= 3
      end

      assert_equal 1, stats.length
      assert stats.first[:booted]
      assert_operator stats.first[:requests], :>=, 3
      assert_operator stats.first[:pid], :>, 0
      assert_in_delta Time.now.to_f, stats.first[:last_checkin], scaled_timeout(5)
    ensure
      stop_cluster(cluster_pid)
    end

    def test_control_server_exposes_cluster_stats
      socket_path = "/tmp/raptor_test_control_#{Process.pid}.sock"
      File.delete(socket_path) rescue nil
      @options[:control_url] = "unix://#{socket_path}"

      with_server do |uri|
        3.times { Net::HTTP.get_response(uri) }

        stats = wait_until do
          response = raw_unix_request(socket_path, "GET /stats HTTP/1.0\r\nHost: localhost\r\n\r\n") rescue nil
          next unless response

          data = JSON.parse(response.split("\r\n\r\n", 2).last, symbolize_names: true)
          status = data.dig(:worker_status, 0, :last_status)
          data if status && status[:requests_count] >= 3 && status[:busy_threads].zero? && status[:backlog].zero?
        end

        assert_equal 1, stats[:workers]
        assert_equal 1, stats[:booted_workers]
        assert_equal 0, stats[:old_workers]
        assert_equal 1, stats[:worker_status].length
        assert_equal @options[:threads], stats.dig(:worker_status, 0, :last_status, :max_threads)
        assert_equal @options[:threads], stats.dig(:worker_status, 0, :last_status, :pool_capacity)
      end

      refute_path_exists socket_path
    ensure
      File.delete(socket_path) rescue nil
    end

    def test_replacement_workers_do_not_retain_control_connections
      socket_path = "/tmp/raptor_test_control_fork_#{Process.pid}_#{object_id}.sock"
      @options[:control_url] = "unix://#{socket_path}"
      events, report = IO.pipe
      cluster = without_output { Cluster.new(@options) }
      control = cluster.instance_variable_get(:@control_server)
      forks = 0
      cluster.options[:before_fork] << proc do
        forks += 1
        next if forks == 1

        report.puts "fork"
        wait_until { control.instance_variable_get(:@client).value }
      end
      cluster.options[:after_worker_boot] << proc { report.puts Process.pid }
      cluster_pid = fork { without_output { cluster.run } }
      cluster.instance_variable_get(:@binder).close

      original_pid = with_timeout { Integer(events.gets) }
      Process.kill("KILL", original_pid)
      assert_equal "fork\n", with_timeout { events.gets }
      client = UNIXSocket.new(socket_path)
      client.write("GET /stats HTTP/1.0\r\n")
      replacement_pid = with_timeout { Integer(events.gets) }
      client.write("\r\n")
      response = with_timeout(2) { client.read }
      stats = JSON.parse(response.split("\r\n\r\n", 2).last, symbolize_names: true)

      refute_equal original_pid, replacement_pid
      assert_equal replacement_pid, stats.dig(:worker_status, 0, :pid)
      response = with_timeout(2) { raw_unix_request(socket_path, "GET /stats HTTP/1.0\r\n\r\n") }
      stats = JSON.parse(response.split("\r\n\r\n", 2).last, symbolize_names: true)
      assert_equal replacement_pid, stats.dig(:worker_status, 0, :pid)
    ensure
      client&.close
      stop_cluster(cluster_pid)
      events&.close
      report&.close
      File.delete(socket_path) rescue nil
    end

    def test_access_log_file_receives_clf_entries
      log_path = "/tmp/raptor_test_access_#{Process.pid}.log"
      File.delete(log_path) rescue nil

      @options[:access_log_file] = log_path

      with_server do |uri|
        Net::HTTP.get_response(uri)

        wait_until { File.exist?(log_path) && !File.read(log_path).empty? }
      end

      assert_match(%r{^127\.0\.0\.1 - - \[[^\]]+\] "GET / HTTP/1\.1" 200 \d+$}, File.read(log_path))
    ensure
      File.delete(log_path) rescue nil
    end

    def test_stdout_file_reopened_on_sighup
      log_path = "/tmp/raptor_test_stdout_#{Process.pid}.log"
      rotated_path = "#{log_path}.1"
      File.delete(log_path) rescue nil
      File.delete(rotated_path) rescue nil

      @options[:stdout_file] = log_path

      cluster = without_output { Cluster.new(@options) }
      server_port = cluster.instance_variable_get(:@server_port)
      cluster_pid = fork { cluster.run }
      cluster.instance_variable_get(:@binder).close

      wait_for_server(server_port)

      wait_until { File.exist?(log_path) && !File.read(log_path).empty? }

      File.rename(log_path, rotated_path)
      refute_path_exists log_path

      Process.kill("HUP", cluster_pid)
      wait_until { File.exist?(log_path) }

      assert_path_exists log_path
    ensure
      stop_cluster(cluster_pid)
      File.delete(log_path) rescue nil
      File.delete(rotated_path) rescue nil
    end

    def test_worker_restart_on_crash
      @options[:workers] = 2
      cluster = without_output { Cluster.new(@options) }
      server_port = cluster.instance_variable_get(:@server_port)
      cluster_pid = fork { without_output { cluster.run } }
      cluster.instance_variable_get(:@binder).close

      wait_for_server(server_port)

      uri = URI("http://127.0.0.1:#{server_port}/")
      assert_equal 200, Net::HTTP.get_response(uri).code.to_i

      worker_pids = child_pids(cluster_pid)
      skip "could not find worker PIDs" if worker_pids.empty?

      Process.kill("KILL", worker_pids.first) rescue nil

      wait_for_server(server_port)
      assert_equal 200, Net::HTTP.get_response(uri).code.to_i
    ensure
      stop_cluster(cluster_pid)
    end

    def test_phased_restart_on_usr1_replaces_workers
      @options[:workers] = 2
      cluster = without_output { Cluster.new(@options) }
      server_port = cluster.instance_variable_get(:@server_port)
      cluster_pid = fork { without_output { cluster.run } }
      cluster.instance_variable_get(:@binder).close

      wait_for_server(server_port)

      original_pids = child_pids(cluster_pid)
      skip "could not find worker PIDs" if original_pids.empty?

      Process.kill("USR1", cluster_pid)

      current_pids = wait_until(timeout: 30) do
        pids = child_pids(cluster_pid)
        pids if pids.length == original_pids.length && (pids & original_pids).empty?
      end

      assert_equal original_pids.length, current_pids.length
      assert_empty current_pids & original_pids
    ensure
      stop_cluster(cluster_pid)
    end

    def test_hot_restart_on_usr2_re_execs_master_and_inherits_listener
      socket_path = "/tmp/raptor_test_hot_restart_#{Process.pid}.sock"
      stats_path = "/tmp/raptor_test_hot_restart_#{Process.pid}.json"
      File.delete(socket_path) rescue nil
      File.delete(stats_path) rescue nil

      raptor_exe = File.expand_path("../../exe/raptor", __dir__)
      lib_path = File.expand_path("../../lib", __dir__)

      cluster_pid = Process.spawn(
        RbConfig.ruby, "-I", lib_path, raptor_exe,
        "-b", "unix://#{socket_path}",
        "-w", "1",
        "--stats-file", stats_path,
        fixture_path("hello_world.ru"),
        out: File::NULL, err: File::NULL
      )

      initial_worker_pid = wait_for_booted_worker_pid(stats_path)

      response = raw_unix_request(socket_path, "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      assert_match(%r{\AHTTP/1\.1 200 OK}, response)

      Process.kill("USR2", cluster_pid)

      restarted_worker_pid = wait_for_booted_worker_pid(stats_path, except: initial_worker_pid)

      refute_equal initial_worker_pid, restarted_worker_pid
      assert_equal cluster_pid, JSON.parse(File.read(stats_path), symbolize_names: true)[:master_pid]

      response = raw_unix_request(socket_path, "GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
      assert_match(%r{\AHTTP/1\.1 200 OK}, response)
    ensure
      stop_cluster(cluster_pid)
      File.delete(socket_path) rescue nil
      File.delete(stats_path) rescue nil
    end

    def test_refork_after_serves_requests_before_during_and_after_promotion
      skip "PR_SET_CHILD_SUBREAPER not available on this platform" unless Subreaper.enable

      @options[:workers] = 2
      @options[:refork_after] = 3
      cluster = without_output { Cluster.new(@options) }
      server_port = cluster.instance_variable_get(:@server_port)
      cluster_pid = fork { without_output { cluster.run } }
      cluster.instance_variable_get(:@binder).close

      wait_for_server(server_port)

      original_pids = descendant_pids(cluster_pid)
      skip "could not find worker PIDs" if original_pids.empty?

      before = 3.times.map { Net::HTTP.get_response(URI("http://127.0.0.1:#{server_port}/")) }

      stop = false
      during = []
      during_thread = Thread.new do
        until stop
          response = Net::HTTP.get_response(URI("http://127.0.0.1:#{server_port}/")) rescue nil
          during << response
          sleep 0.01
        end
      end

      wait_until(timeout: 60) { (descendant_pids(cluster_pid) - original_pids).length >= original_pids.length }

      stop = true
      during_thread.join

      after = 3.times.map { Net::HTTP.get_response(URI("http://127.0.0.1:#{server_port}/")) }

      assert before.all? { |response| response.code.to_i == 200 }
      assert during.any? { |response| response&.code&.to_i == 200 }
      assert after.all? { |response| response.code.to_i == 200 }
    ensure
      stop_cluster(cluster_pid)
    end

    def test_refork_closes_idle_keepalive_connections
      skip "PR_SET_CHILD_SUBREAPER not available on this platform" unless Subreaper.enable

      socket_path = "/tmp/raptor_test_refork_#{Process.pid}.sock"
      stats_path = "/tmp/raptor_test_refork_#{Process.pid}.json"
      File.delete(socket_path) rescue nil
      File.delete(stats_path) rescue nil
      @options[:binds] = ["unix://#{socket_path}"]
      @options[:refork_after] = 1
      @options[:stats_file] = stats_path
      cluster = without_output { Cluster.new(@options) }
      cluster_pid = fork { without_output { cluster.run } }
      cluster.instance_variable_get(:@binder).close

      original_pid = wait_for_booted_worker_pid(stats_path)

      client_socket = UNIXSocket.new(socket_path)
      client_socket.write("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")

      response = +""
      with_timeout do
        response << client_socket.readpartial(1024) until response.include?("Hello, World!")
      end

      wait_for_booted_worker_pid(stats_path, except: original_pid)

      assert_nil with_timeout { client_socket.read(1) }
    ensure
      client_socket&.close
      stop_cluster(cluster_pid)
      File.delete(socket_path) rescue nil
      File.delete(stats_path) rescue nil
    end

    def test_master_replaces_crashed_seed_forked_worker
      skip "PR_SET_CHILD_SUBREAPER not available on this platform" unless Subreaper.enable

      stats_path = "/tmp/raptor_test_refork_crash_#{Process.pid}.json"
      File.delete(stats_path) rescue nil
      @options[:refork_after] = 1
      @options[:stats_file] = stats_path
      cluster = without_output { Cluster.new(@options) }
      server_port = cluster.instance_variable_get(:@server_port)
      cluster_pid = fork { without_output { cluster.run } }
      cluster.instance_variable_get(:@binder).close

      original_pid = wait_for_booted_worker_pid(stats_path)
      Net::HTTP.get_response(URI("http://127.0.0.1:#{server_port}/"))
      seed_forked_pid = wait_for_booted_worker_pid(stats_path, except: original_pid)

      Process.kill("KILL", seed_forked_pid)

      wait_for_booted_worker_pid(stats_path, except: [original_pid, seed_forked_pid])
      response = Net::HTTP.get_response(URI("http://127.0.0.1:#{server_port}/"))

      assert_equal 200, response.code.to_i
      assert_equal "Hello, World!", response.body
    ensure
      stop_cluster(cluster_pid)
      File.delete(stats_path) rescue nil
    end

    def test_worker_drain_timeout_force_kills_hanging_app_threads
      @options[:rackup] = fixture_path("slow_path.ru")
      @options[:worker_drain_timeout] = 1
      @options[:worker_shutdown_timeout] = GC.stress ? 20 : 5

      cluster = without_output { Cluster.new(@options) }
      server_port = cluster.instance_variable_get(:@server_port)
      cluster_pid = fork { without_output { cluster.run } }
      cluster.instance_variable_get(:@binder).close

      wait_for_server(server_port)

      client_socket = TCPSocket.new("127.0.0.1", server_port)
      client_socket.write("GET /slow HTTP/1.1\r\nHost: localhost\r\n\r\n")
      sleep 0.3

      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      Process.kill("TERM", cluster_pid)
      Process.wait(cluster_pid)
      cluster_pid = nil
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start

      assert_operator elapsed, :<, @options[:worker_shutdown_timeout] - 1
    ensure
      client_socket&.close
      stop_cluster(cluster_pid)
    end

    def test_cluster_shuts_down_promptly_with_active_keepalive_pipeline
      @options[:rackup] = fixture_path("slow_response.ru")

      cluster = without_output { Cluster.new(@options) }
      server_port = cluster.instance_variable_get(:@server_port)
      cluster_pid = fork { without_output { cluster.run } }
      cluster.instance_variable_get(:@binder).close

      wait_for_server(server_port)

      client_socket = TCPSocket.new("127.0.0.1", server_port)
      client_socket.setsockopt(Socket::IPPROTO_TCP, Socket::TCP_NODELAY, 1)

      client_thread = Thread.new do
        loop do
          client_socket.write("GET / HTTP/1.1\r\nHost: localhost\r\n\r\n")
          response = +""
          response << client_socket.readpartial(1024) until response.include?("ok")
        rescue
          break
        end
      end

      sleep 0.3

      start = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      Process.kill("TERM", cluster_pid)
      Process.wait(cluster_pid)
      cluster_pid = nil
      elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - start

      client_thread.join

      assert_operator elapsed, :<, scaled_timeout(2)
    ensure
      client_socket&.close
      stop_cluster(cluster_pid)
    end

    def test_before_fork_hooks_run_in_the_master_before_every_fork
      marker_path = "/tmp/raptor_test_before_fork_#{Process.pid}.marker"
      File.delete(marker_path) rescue nil

      @options[:workers] = 2
      @options[:before_fork] = [proc { File.open(marker_path, "a") { |file| file.puts Process.pid } }]

      cluster = without_output { Cluster.new(@options) }
      server_port = cluster.instance_variable_get(:@server_port)
      cluster_pid = fork { without_output { cluster.run } }
      cluster.instance_variable_get(:@binder).close

      wait_for_server(server_port)

      lines = wait_until(timeout: 10) do
        existing = File.exist?(marker_path) ? File.read(marker_path).lines.map(&:strip) : []
        existing if existing.length == 2
      end

      assert_equal [cluster_pid.to_s, cluster_pid.to_s], lines
    ensure
      stop_cluster(cluster_pid)
      File.delete(marker_path) rescue nil
    end

    def test_after_fork_hooks_restore_parent_resources_when_forking_fails
      [:before, :fork, :after].each do |failure|
        events, report = IO.pipe
        cluster_pid = fork do
          events.close
          cluster = without_output { Cluster.new(@options) }
          server = Embedded.new(->(_env) { [200, {}, [Process.pid.to_s]] }).start
          cluster.options[:before_fork] << proc do
            server.pause
            raise "before failed" if failure == :before
          end
          if failure == :fork
            cluster.define_singleton_method(:fork) { |&_| raise Errno::EAGAIN, "fork failed" }
          end
          cluster.options[:after_fork] << proc { raise "after failed" } if failure == :after
          cluster.options[:after_fork] << proc do
            server.resume
            response = Net::HTTP.get(URI("http://127.0.0.1:#{server.port}/"))
            report.puts "#{Process.pid}:#{response}"
          end
          cluster.options[:before_worker_boot] << proc { server.shutdown }

          without_output do
            cluster.run
          rescue => error
            report.puts error.message
          ensure
            server.shutdown
          end
          report.close
          exit!(0)
        end
        report.close

        with_timeout(10) do
          assert_equal "#{cluster_pid}:#{cluster_pid}\n", events.readline
          assert_includes events.readline, "#{failure} failed"
          assert_predicate Process.waitpid2(cluster_pid).last, :success?
          cluster_pid = nil
          assert_no_more_events(events)
        end
      ensure
        stop_cluster(cluster_pid)
        [events, report].each { |io| io&.close unless io&.closed? }
      end
    end

    def test_before_worker_boot_hooks_block_requests_on_initial_boot_and_crash_replacement
      assert_worker_boot_hooks_block_requests(replacement: :crash)
    end

    def test_before_worker_boot_hooks_block_requests_on_refork
      skip "PR_SET_CHILD_SUBREAPER not available on this platform" unless Subreaper.enable

      assert_worker_boot_hooks_block_requests(replacement: :refork)
    end

    def test_systemd_ready_waits_for_all_workers_while_plugin_remains_available
      with_systemd_boot_barriers do |cluster, pid, notify, hooks, releases, plugin_path|
        2.times { with_timeout(10) { hooks.gets } }

        stats = with_timeout do
          UNIXSocket.open(plugin_path) { |socket| JSON.parse(socket.gets, symbolize_names: true) }
        end
        assert_equal pid, stats[:pid]
        assert_equal 0, stats.dig(:stats, :booted_workers)
        refute notify.wait_readable(0.3), "READY must wait for blocked boot hooks"

        releases[0].write("r")
        wait_until { cluster.stats[0][:booted] }
        refute notify.wait_readable(0.3), "one booted worker is not enough"

        releases[1].write("r")
        assert notify.wait_readable(scaled_timeout(10)), "READY was not sent after all workers booted"
        assert_equal "READY=1\nMAINPID=#{pid}", notify.recv(1024)
        refute notify.wait_readable(0.3), "READY must be sent exactly once"
      end
    end

    def test_systemd_ready_waits_for_replacement_after_boot_hook_failure
      with_systemd_boot_barriers do |cluster, pid, notify, hooks, releases, _plugin_path|
        workers = 2.times.map { with_timeout(10) { hooks.gets.split(":").map(&:to_i) } }.to_h
        releases[0].write("f")
        replacement_index, replacement_pid = with_timeout(10) { hooks.gets.split(":").map(&:to_i) }
        assert_equal 0, replacement_index
        refute_equal workers[0], replacement_pid

        releases[1].write("r")
        wait_until { cluster.stats[1][:booted] }
        refute notify.wait_readable(0.3), "a failed boot hook must not make the cluster ready"

        releases[0].write("r")
        assert notify.wait_readable(scaled_timeout(10)), "READY was not sent after the replacement booted"
        assert_equal "READY=1\nMAINPID=#{pid}", notify.recv(1024)
        refute notify.wait_readable(0.3), "READY must be sent exactly once"
      end
    end

    def test_systemd_ready_rejects_a_stale_booted_slot_during_replacement
      with_systemd_boot_barriers do |cluster, pid, notify, hooks, releases, _plugin_path|
        workers = 2.times.map { with_timeout(10) { hooks.gets.split(":").map(&:to_i) } }.to_h
        releases[0].write("r")
        stale = wait_until { cluster.stats[0] if cluster.stats[0][:booted] }
        Process.kill("KILL", workers[0])
        replacement_index, replacement_pid = with_timeout(10) { hooks.gets.split(":").map(&:to_i) }
        assert_equal 0, replacement_index
        refute_equal workers[0], replacement_pid

        # Preserve the old booted slot while the replacement is held in its
        # hook, as can happen before a newly forked worker first writes stats.
        cluster.instance_variable_get(:@stats).write(0, **stale.reject { |key, _| key == :index })
        releases[1].write("r")
        wait_until { cluster.stats[1][:booted] }
        refute notify.wait_readable(0.3), "the previous PID's booted slot must not count as ready"

        releases[0].write("r")
        assert notify.wait_readable(scaled_timeout(10)), "READY was not sent after the current workers booted"
        assert_equal "READY=1\nMAINPID=#{pid}", notify.recv(1024)
        refute notify.wait_readable(0.3), "READY must be sent exactly once"
      end
    end

    def test_before_worker_shutdown_hooks_run_in_each_worker_before_graceful_exit
      marker_path = "/tmp/raptor_test_before_worker_shutdown_#{Process.pid}.marker"
      File.delete(marker_path) rescue nil

      @options[:workers] = 1
      @options[:before_worker_shutdown] = [proc { |index| File.write(marker_path, "#{index}:#{Process.pid}") }]

      cluster = without_output { Cluster.new(@options) }
      server_port = cluster.instance_variable_get(:@server_port)
      cluster_pid = fork { without_output { cluster.run } }
      cluster.instance_variable_get(:@binder).close

      wait_for_server(server_port)

      worker_pid = child_pids(cluster_pid).first

      Process.kill("TERM", cluster_pid)
      Process.wait(cluster_pid)
      cluster_pid = nil

      assert_equal "0:#{worker_pid}", File.read(marker_path)
    ensure
      stop_cluster(cluster_pid)
      File.delete(marker_path) rescue nil
    end

    def test_worker_local_statistics_distinguish_queued_work_and_detached_responses
      commands, command = IO.pipe
      snapshots, snapshot = IO.pipe
      entered, enter = IO.pipe
      release, resume = IO.pipe
      detached = DetachedBody.new
      @options[:threads] = @options[:max_threads] = 1
      @options[:after_worker_boot] = [proc do |index, worker|
        Thread.new do
          while (operation = commands.read(1)) && !operation.empty?
            detached.close if operation == "c"
            snapshot.puts JSON.generate(index: index, pid: Process.pid, idle: worker.idle?, stats: worker.stats)
          end
        end
      end]
      @options[:app] = ->(env) do
        if env["PATH_INFO"] == "/hold"
          enter.puts "entered"
          release.read(1)
        elsif env["PATH_INFO"] == "/detached"
          next [200, {}, detached]
        end

        [200, {}, ["ok"]]
      end
      cluster = without_output { Cluster.new(@options) }
      port = cluster.instance_variable_get(:@server_port)
      cluster_pid = fork do
        [command, snapshots, entered, resume].each(&:close)
        without_output { cluster.run }
      end
      [commands, snapshot, enter, release].each(&:close)
      cluster.instance_variable_get(:@binder).close
      read_stats = ->(operation = "s") do
        command.write(operation)
        JSON.parse(with_timeout { snapshots.readline }, symbolize_names: true)
      end
      wait_for_server(port)
      initial = wait_until do
        data = read_stats.call
        data if data[:idle]
      end

      assert_equal 0, initial[:index]
      refute_equal Process.pid, initial[:pid]
      assert_equal 1, initial.dig(:stats, :pool_capacity)

      clients = Array.new(2) { TCPSocket.new("127.0.0.1", port) }
      clients.first.write("GET /hold HTTP/1.0\r\n\r\n")
      assert_equal "entered\n", with_timeout { entered.readline }
      clients.last.write("GET /hold HTTP/1.0\r\n\r\n")
      busy = wait_until do
        data = read_stats.call
        data if data.dig(:stats, :backlog) == 1
      end

      refute busy[:idle]
      assert_equal 1, busy.dig(:stats, :busy_threads)
      assert_equal 0, busy.dig(:stats, :pool_capacity)
      resume.write("r")
      assert_includes with_timeout { clients.first.read }, "ok"
      assert_equal "entered\n", with_timeout { entered.readline }
      refute read_stats.call[:idle]
      resume.write("r")
      assert_includes with_timeout { clients.last.read }, "ok"
      wait_until { read_stats.call[:idle] }

      stream = TCPSocket.new("127.0.0.1", port)
      stream.write("GET /detached HTTP/1.0\r\n\r\n")
      streaming = wait_until do
        data = read_stats.call
        data if data.dig(:stats, :detached_responses) == 1 && data.dig(:stats, :busy_threads).zero?
      end
      refute streaming[:idle]
      assert_equal 0, streaming.dig(:stats, :backlog)
      read_stats.call("c")
      assert_includes with_timeout { stream.read }, "200 OK"
      wait_until { read_stats.call[:idle] }
    ensure
      resume&.close unless resume&.closed?
      command&.close unless command&.closed?
      clients&.each(&:close)
      stream&.close
      stop_cluster(cluster_pid)
      [commands, snapshots, snapshot, entered, enter, release].each { |io| io&.close unless io&.closed? }
    end

    def test_after_worker_drain_hooks_wait_for_response_cleanup
      [false, true].each { |detached| assert_worker_drain_order(detached: detached) }
    end

    def test_after_worker_drain_hooks_run_after_the_drain_timeout
      [false, true].each { |detached| assert_worker_drain_order(detached: detached, timeout: true) }
    end

    def test_before_refork_hooks_run_in_the_worker_being_promoted_to_seed
      skip "PR_SET_CHILD_SUBREAPER not available on this platform" unless Subreaper.enable

      marker_path = "/tmp/raptor_test_before_refork_#{Process.pid}.marker"
      File.delete(marker_path) rescue nil

      @options[:workers] = 2
      @options[:refork_after] = 3
      @options[:before_refork] = [proc { File.write(marker_path, Process.pid.to_s) }]

      cluster = without_output { Cluster.new(@options) }
      server_port = cluster.instance_variable_get(:@server_port)
      cluster_pid = fork { without_output { cluster.run } }
      cluster.instance_variable_get(:@binder).close

      wait_for_server(server_port)

      original_pids = descendant_pids(cluster_pid)
      skip "could not find worker PIDs" if original_pids.empty?

      10.times { Net::HTTP.get_response(URI("http://127.0.0.1:#{server_port}/")) }

      wait_until(timeout: 60) { File.exist?(marker_path) && !File.read(marker_path).empty? }

      assert_includes original_pids, File.read(marker_path).to_i
    ensure
      stop_cluster(cluster_pid)
      File.delete(marker_path) rescue nil
    end

    def test_seed_fork_hooks_quiesce_and_restore_seed_owned_listeners
      skip "PR_SET_CHILD_SUBREAPER not available on this platform" unless Subreaper.enable

      events, report = IO.pipe
      auxiliary = nil
      promoting = false
      @options[:refork_after] = 10_000
      @options[:before_refork] = [proc { promoting = true }]
      @options[:before_worker_boot] = [proc do
        auxiliary&.shutdown
        auxiliary = nil
        promoting = false
      end]
      @options[:after_worker_drain] = [proc do
        if promoting
          auxiliary = Embedded.new(->(_env) { [200, {}, [Process.pid.to_s]] }, http1: { ractors: 1 }).start
          report.puts "ready:#{Process.pid}:#{auxiliary.port}"
        end
      end]
      @options[:before_seed_fork] = [proc do
        auxiliary.pause
        report.puts "paused:#{Process.pid}"
      end]
      @options[:after_seed_fork] = [proc do
        auxiliary.resume
        report.puts "resumed:#{Process.pid}"
      end]
      cluster = without_output { Cluster.new(@options) }
      port = cluster.instance_variable_get(:@server_port)
      cluster_pid = fork do
        events.close
        without_output { cluster.run }
      end
      report.close
      cluster.instance_variable_get(:@binder).close
      wait_for_server(port)
      original = wait_until { cluster.stats.first[:pid] if cluster.stats.first[:booted] }
      Process.kill("URG", cluster_pid)

      with_timeout(20) do
        event, seed_pid, auxiliary_port = events.readline.strip.split(":")
        assert_equal "ready", event
        assert_equal original, seed_pid.to_i
        previous_worker = original
        2.times do |generation|
          assert_equal "paused:#{original}\n", events.readline
          assert_equal "resumed:#{original}\n", events.readline
          worker = wait_until do
            data = cluster.stats.first
            data[:pid] if data[:booted] && data[:pid] != previous_worker
          end
          previous_worker = worker
          wait_for_server(port)
          assert_equal original.to_s, Net::HTTP.get(URI("http://127.0.0.1:#{auxiliary_port}/"))
          Process.kill("KILL", worker) if generation.zero?
        end

        Process.kill("TERM", cluster_pid)
        assert_predicate Process.waitpid2(cluster_pid).last, :success?
        cluster_pid = nil
        assert_no_more_events(events)
        TCPServer.open("127.0.0.1", auxiliary_port.to_i) { |listener| assert_equal auxiliary_port.to_i, listener.addr[1] }
      end
    ensure
      stop_cluster(cluster_pid)
      [events, report].each { |io| io&.close unless io&.closed? }
    end

    def test_after_worker_exit_hooks_report_reaped_workers_before_replacement
      events, report = IO.pipe
      @options[:after_worker_exit] = [proc do |index, pid, status|
        alive = begin
          Process.kill(0, pid)
          true
        rescue Errno::ESRCH
          false
        end
        report.puts JSON.generate(
          master: Process.pid, index: index, pid: pid, alive: alive,
          exitstatus: status.exitstatus, termsig: status.termsig
        )
      end]
      @options[:before_worker_boot] = [proc { report.puts "boot:#{Process.pid}" }]
      cluster = without_output { Cluster.new(@options) }
      port = cluster.instance_variable_get(:@server_port)
      cluster_pid = fork do
        events.close
        without_output { cluster.run }
      end
      report.close
      cluster.instance_variable_get(:@binder).close
      wait_for_server(port)

      with_timeout(15) do
        worker_pid = events.readline.split(":").last.to_i
        ["KILL", "TERM"].each do |signal|
          Process.kill(signal, worker_pid)
          event = JSON.parse(events.readline, symbolize_names: true)

          assert_equal cluster_pid, event[:master]
          assert_equal 0, event[:index]
          assert_equal worker_pid, event[:pid]
          refute event[:alive]
          assert_equal(signal == "KILL" ? { exitstatus: nil, termsig: Signal.list[signal] } :
            { exitstatus: 0, termsig: nil }, event.slice(:exitstatus, :termsig))

          boot = events.readline
          assert_match(/\Aboot:\d+\n\z/, boot)
          worker_pid = boot.split(":").last.to_i
          refute_equal event[:pid], worker_pid
          wait_for_server(port)
        end

        Process.kill("TERM", cluster_pid)
        event = JSON.parse(events.readline, symbolize_names: true)
        assert_equal worker_pid, event[:pid]
        assert_equal 0, event[:exitstatus]
        assert_predicate Process.waitpid2(cluster_pid).last, :success?
        cluster_pid = nil
        assert_no_more_events(events)
      end
    ensure
      stop_cluster(cluster_pid)
      [events, report].each { |io| io&.close unless io&.closed? }
    end

    def test_mixed_requests_share_a_drain_deadline_and_leave_time_for_cleanup
      events, report = IO.pipe
      @options[:threads] = 2
      @options[:max_threads] = 2
      @options[:worker_drain_timeout] = scaled_timeout(3)
      @options[:worker_shutdown_timeout] = scaled_timeout(5)
      @options[:after_worker_drain] = [proc do
        report.puts "drained"
        sleep 0.5
        report.puts "flushed"
      end]
      @options[:app] = ->(env) do
        case env["PATH_INFO"]
        when "/detached"
          body = DetachedBody.new
          body.on_open { report.puts "detached opened" }
          body.on_close { report.puts "detached closed" }
          [200, {}, body]
        when "/hold"
          begin
            report.puts "request opened"
            sleep
          ensure
            report.puts "request closed"
          end
        else
          [200, {}, ["ok"]]
        end
      end
      cluster = without_output { Cluster.new(@options) }
      port = cluster.instance_variable_get(:@server_port)
      cluster_pid = fork do
        events.close
        without_output { cluster.run }
      end
      report.close
      cluster.instance_variable_get(:@binder).close
      wait_for_server(port)
      detached = TCPSocket.new("127.0.0.1", port)
      request = TCPSocket.new("127.0.0.1", port)

      with_timeout(10) do
        detached.write("GET /detached HTTP/1.0\r\n\r\n")
        assert_equal "detached opened\n", events.readline
        request.write("GET /hold HTTP/1.0\r\n\r\n")
        assert_equal "request opened\n", events.readline
        Process.kill("TERM", cluster_pid)

        assert_equal "detached closed\n", events.readline
        assert_equal "request closed\n", events.readline
        assert_equal "drained\n", events.readline
        assert_equal "flushed\n", events.readline
        assert_predicate Process.waitpid2(cluster_pid).last, :success?
        cluster_pid = nil
      end
    ensure
      detached&.close
      request&.close
      stop_cluster(cluster_pid)
      [events, report].each { |io| io&.close unless io&.closed? }
    end

    def test_after_worker_exit_hooks_report_workers_killed_at_the_shutdown_timeout
      events, report = IO.pipe
      @options[:worker_shutdown_timeout] = 1
      @options[:before_worker_shutdown] = [proc { sleep }]
      @options[:after_worker_drain] = [proc { report.puts "drained" }]
      @options[:after_worker_exit] = [proc do |index, pid, status|
        report.puts "#{index}:#{pid}:#{status.termsig}"
      end]
      cluster = without_output { Cluster.new(@options) }
      port = cluster.instance_variable_get(:@server_port)
      cluster_pid = fork do
        events.close
        without_output { cluster.run }
      end
      report.close
      cluster.instance_variable_get(:@binder).close
      wait_for_server(port)
      worker_pid = wait_until { cluster.stats.first[:pid] if cluster.stats.first[:booted] }

      Process.kill("TERM", cluster_pid)
      with_timeout(10) do
        assert_equal "0:#{worker_pid}:#{Signal.list["KILL"]}\n", events.readline
        assert_predicate Process.waitpid2(cluster_pid).last, :success?
        cluster_pid = nil
        assert_no_more_events(events)
      end
    ensure
      stop_cluster(cluster_pid)
      [events, report].each { |io| io&.close unless io&.closed? }
    end

    def test_after_worker_exit_hooks_wait_for_a_promoted_seed_to_exit
      skip "PR_SET_CHILD_SUBREAPER not available on this platform" unless Subreaper.enable

      events, report = IO.pipe
      @options[:refork_after] = 10_000
      @options[:before_refork] = [proc { report.puts "seed:#{Process.pid}" }]
      @options[:after_worker_exit] = [proc { |_, pid, _| report.puts "exit:#{pid}" }]
      cluster = without_output { Cluster.new(@options) }
      port = cluster.instance_variable_get(:@server_port)
      cluster_pid = fork do
        events.close
        without_output { cluster.run }
      end
      report.close
      cluster.instance_variable_get(:@binder).close
      wait_for_server(port)
      original_pid = wait_until { cluster.stats.first[:pid] if cluster.stats.first[:booted] }

      Process.kill("URG", cluster_pid)
      with_timeout(15) do
        assert_equal "seed:#{original_pid}\n", events.readline
        wait_until { cluster.stats.first[:pid] != original_pid && cluster.stats.first[:booted] }
        replacement_pid = cluster.stats.first[:pid]
        refute events.wait_readable(0.2)
        assert_equal "Hello, World!", Net::HTTP.get(URI("http://127.0.0.1:#{port}/"))

        Process.kill("TERM", cluster_pid)
        assert_predicate Process.waitpid2(cluster_pid).last, :success?
        cluster_pid = nil
        assert_equal ["exit:#{original_pid}\n", "exit:#{replacement_pid}\n"].sort, Array.new(2) { events.readline }.sort
        assert_no_more_events(events)
      end
    ensure
      stop_cluster(cluster_pid)
      [events, report].each { |io| io&.close unless io&.closed? }
    end

    def test_server_thread_survives_reset_connections
      cluster = without_output { Cluster.new(@options) }
      server_port = cluster.instance_variable_get(:@server_port)

      cluster_pid = fork do
        TCPSocket.prepend(Module.new do
          define_method(:remote_address) do
            Thread.current[:_test_remote_address_count] = (Thread.current[:_test_remote_address_count] || 0) + 1
            raise Errno::EINVAL if Thread.current[:_test_remote_address_count] == 1

            super()
          end
        end)
        without_output { cluster.run }
      end
      cluster.instance_variable_get(:@binder).close

      wait_for_server(server_port)

      response = raw_split_request(server_port)

      assert_match(/200 OK/, response)
      assert_match(/Hello, World!/, response)
    ensure
      stop_cluster(cluster_pid)
    end

    def test_reactor_thread_survives_unexpected_error
      cluster = without_output { Cluster.new(@options) }
      server_port = cluster.instance_variable_get(:@server_port)

      cluster_pid = fork do
        IO::Event::Selector.default.prepend(Module.new do
          define_method(:select) do |*args, &block|
            Thread.current[:_test_select_count] = (Thread.current[:_test_select_count] || 0) + 1
            Kernel.raise "injected reactor failure" if Thread.current[:_test_select_count] == 1

            super(*args, &block)
          end
        end)
        without_output { cluster.run }
      end
      cluster.instance_variable_get(:@binder).close

      wait_for_server(server_port)

      response = raw_split_request(server_port)

      assert_match(/200 OK/, response)
      assert_match(/Hello, World!/, response)
    ensure
      stop_cluster(cluster_pid)
    end

    def test_pipeline_collector_survives_handler_error
      cluster = without_output { Cluster.new(@options) }
      server_port = cluster.instance_variable_get(:@server_port)

      cluster_pid = fork do
        Http1.prepend(Module.new do
          define_method(:handle_parsed_request) do |*args|
            Thread.current[:_test_handle_count] = (Thread.current[:_test_handle_count] || 0) + 1
            raise "injected collector failure" if Thread.current[:_test_handle_count] == 1

            super(*args)
          end
        end)
        without_output { cluster.run }
      end
      cluster.instance_variable_get(:@binder).close

      wait_for_server(server_port)

      raw_split_request(server_port) rescue nil
      response = raw_split_request(server_port)

      assert_match(/200 OK/, response)
      assert_match(/Hello, World!/, response)
    ensure
      stop_cluster(cluster_pid)
    end

    private

    def assert_no_more_events(events)
      # A parallel test may have inherited the write end, delaying EOF.
      assert_includes [nil, :wait_readable], events.read_nonblock(1, exception: false)
    end

    def assert_worker_drain_order(detached:, timeout: false)
      events, report = IO.pipe
      release, resume = IO.pipe
      @options[:worker_drain_timeout] = timeout ? 1 : scaled_timeout(5)
      @options[:worker_shutdown_timeout] = scaled_timeout(15)
      @options[:before_worker_shutdown] = [proc { report.puts "before" }]
      @options[:after_worker_drain] = [
        proc { |index| report.puts "after:#{index}:#{Process.pid}" },
        proc { report.puts "flushed" }
      ]
      @options[:app] = ->(env) do
        next [200, {}, ["ok"]] unless env["PATH_INFO"] == "/hold"

        body = if detached
          DetachedBody.new.tap do |stream|
            stream.on_open { report.puts "opened" }
            stream.on_close { report.puts "closed" }
          end
        else
          Object.new.tap do |stream|
            stream.define_singleton_method(:each) do |&block|
              report.puts "opened"
              release.read(1)
              block.call("finished")
            end
            stream.define_singleton_method(:close) { report.puts "closed" }
          end
        end
        if detached && !timeout
          Thread.new do
            release.read(1)
            body.try_write("finished")
            body.close
          end
        end

        [200, {}, body]
      end

      cluster = without_output { Cluster.new(@options) }
      port = cluster.instance_variable_get(:@server_port)
      cluster_pid = fork do
        events.close
        resume.close
        without_output { cluster.run }
      end
      report.close
      release.close
      cluster.instance_variable_get(:@binder).close
      wait_for_server(port)
      client = TCPSocket.new("127.0.0.1", port)
      client.write("GET /hold HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")

      with_timeout(15) do
        assert_equal "opened\n", events.readline
        Process.kill("TERM", cluster_pid)
        assert_equal "before\n", events.readline
        refute events.wait_readable(0.2)
        resume.write("r") unless timeout
        assert_equal "closed\n", events.readline
        worker_pid = cluster.stats.first[:pid]
        assert_equal "after:0:#{worker_pid}\n", events.readline
        assert_equal "flushed\n", events.readline
        assert_predicate Process.waitpid2(cluster_pid).last, :success?
        cluster_pid = nil
      end
      assert_includes client.read, "finished" unless timeout
    ensure
      resume&.close
      client&.close
      stop_cluster(cluster_pid)
      [events, report, release].each { |io| io&.close unless io&.closed? }
    end

    def with_systemd_boot_barriers
      directory = Dir.mktmpdir("raptor-ready-", "/tmp")
      notify_path = File.join(directory, "notify.sock")
      plugin_path = File.join(directory, "plugin.sock")
      notify = Socket.new(Socket::AF_UNIX, Socket::SOCK_DGRAM, 0)
      notify.bind(Socket.pack_sockaddr_un(notify_path))
      hook_reader, hook_writer = IO.pipe
      releases = Array.new(2) { IO.pipe }
      @options[:workers] = 2
      @options[:plugins] = [:fixture_listener]
      @options[:plugin_test] = { socket: plugin_path, events: File.join(directory, "events.jsonl") }
      cluster = without_output { Cluster.new(@options) }
      cluster_pid = fork do
        notify.close
        hook_reader.close
        releases.each { |_, writer| writer.close }
        ENV["NOTIFY_SOCKET"] = notify_path
        require fixture_path("plugins/raptor/plugin/fixture_listener")
        cluster.options[:before_worker_boot] << proc do |index|
          hook_writer.puts "#{index}:#{Process.pid}"
          raise "injected boot hook failure" if releases[index][0].read(1) == "f"
        end
        without_output { cluster.run }
      end
      cluster.instance_variable_get(:@binder).close
      hook_writer.close
      releases.each { |reader, _| reader.close }

      yield cluster, cluster_pid, notify, hook_reader, releases.map(&:last), plugin_path
    ensure
      releases&.each { |_, writer| writer.close unless writer.closed? }
      stop_cluster(cluster_pid)
      [hook_reader, hook_writer, *releases.to_a.flatten, notify].each do |io|
        io&.close unless io&.closed?
      end
      cluster&.instance_variable_get(:@stats)&.unmap
      FileUtils.remove_entry(directory) if directory
    end

    def assert_worker_boot_hooks_block_requests(replacement:)
      hook_reader, hook_writer = IO.pipe
      release_reader, release_writer = IO.pipe
      app_reader, app_writer = IO.pipe
      callbacks = []
      @options[:refork_after] = 1000 if replacement == :refork
      @options[:before_worker_boot] = [
        proc { callbacks = [:first] },
        proc do |index|
          hook_writer.puts "#{Process.pid}:#{index}"
          release_reader.read(1)
          callbacks << index
        end,
        proc { callbacks << :last }
      ]
      @options[:app] = ->(_env) {
        app_writer.write("a")
        [200, { "content-type" => "application/json" }, [JSON.generate(callbacks)]]
      }

      cluster = without_output { Cluster.new(@options) }
      server_port = cluster.instance_variable_get(:@server_port)
      cluster_pid = fork do
        hook_reader.close
        release_writer.close
        app_reader.close
        without_output { cluster.run }
      end
      cluster.instance_variable_get(:@binder).close
      hook_writer.close
      release_reader.close
      app_writer.close

      client_socket = nil
      original_pid = nil
      2.times do |boot|
        worker_pid, index = with_timeout(10) { hook_reader.gets.split(":").map(&:to_i) }
        assert_equal 0, index
        refute_equal original_pid, worker_pid if original_pid
        original_pid ||= worker_pid

        worker = cluster.stats.first
        assert_equal worker_pid, worker[:pid]
        refute worker[:booted], "worker must not announce boot while its hook is blocked"

        client_socket = TCPSocket.new("127.0.0.1", server_port)
        client_socket.write("GET / HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n")
        refute app_reader.wait_readable(0.5), "boot #{boot}: request entered the app before the hook completed"

        release_writer.write("r")
        assert_equal "a", with_timeout { app_reader.read(1) }
        response = with_timeout { client_socket.read }
        assert_match(%r{\AHTTP/1\.1 200 OK}, response)
        assert_equal ["first", 0, "last"], JSON.parse(response.split("\r\n\r\n", 2).last)
        client_socket.close
        client_socket = nil

        next unless boot.zero?

        wait_until { cluster.stats.first[:booted] }
        if replacement == :crash
          Process.kill("KILL", worker_pid)
        else
          Process.kill("URG", cluster_pid)
        end
      end
    ensure
      release_writer&.close unless release_writer&.closed?
      client_socket&.close
      stop_cluster(cluster_pid)
      [hook_reader, hook_writer, release_reader, app_reader, app_writer].each do |io|
        io&.close unless io&.closed?
      end
    end

    def child_pids(pid)
      `pgrep -P #{pid}`.strip.split.map(&:to_i).reject(&:zero?).sort
    end

    def descendant_pids(pid)
      direct = child_pids(pid)
      (direct + direct.flat_map { |child| descendant_pids(child) }).sort
    end

    def wait_for_booted_worker_pid(stats_path, except: nil, timeout: 20)
      wait_until(timeout: timeout) do
        next unless File.exist?(stats_path)

        data = JSON.parse(File.read(stats_path), symbolize_names: true) rescue nil
        worker = data&.dig(:workers)&.find { |entry| entry[:booted] && !Array(except).include?(entry[:pid]) }
        worker&.fetch(:pid)
      end
    end

    def environment_in_subprocess(rack_env:, rails_env:)
      reader, writer = IO.pipe
      pid = fork do
        reader.close
        rack_env ? ENV["RACK_ENV"] = rack_env : ENV.delete("RACK_ENV")
        rails_env ? ENV["RAILS_ENV"] = rails_env : ENV.delete("RAILS_ENV")
        cluster = without_output { Cluster.new(@options) }
        writer.write(cluster.instance_variable_get(:@environment))
        writer.close
        exit!(0)
      end
      writer.close
      value = reader.read
      Process.wait(pid)
      value
    ensure
      reader&.close
      writer&.close
    end
  end
end

#!/usr/bin/env ruby
# frozen_string_literal: true

# Tencent Cloud Agent Runtime (AGS) compatibility smoke test.
#
# Required environment variables:
#   E2B_API_KEY=ark_xxx
#   E2B_DOMAIN=ap-guangzhou.tencentags.com
#
# Optional environment variables:
#   AGS_TEMPLATE=ace-apex-v1
#   AGS_SANDBOX_TIMEOUT=300

require_relative "../lib/e2b"

required_envs = %w[E2B_API_KEY E2B_DOMAIN]
missing_envs = required_envs.select { |name| ENV[name].to_s.empty? }

unless missing_envs.empty?
  warn "Missing required environment variables: #{missing_envs.join(", ")}"
  exit 1
end

template = ENV.fetch("AGS_TEMPLATE", "ace-apex-v1")
timeout = Integer(ENV.fetch("AGS_SANDBOX_TIMEOUT", "300"), 10)
sandbox = nil
background_handle = nil

begin
  puts "[1/5] Creating Tencent AGS sandbox from #{template.inspect}..."
  sandbox = E2B::Sandbox.create(template: template, timeout: timeout)
  puts "      sandbox_id=#{sandbox.sandbox_id}"

  stdout = +""
  stderr = +""
  puts "[2/5] Verifying command execution and streaming output..."
  result = sandbox.commands.run(
    "printf 'ags-stdout\\n'; printf 'ags-stderr\\n' >&2",
    user: "root",
    on_stdout: lambda { |chunk|
      stdout << chunk
      print "      stdout: #{chunk}"
    },
    on_stderr: lambda { |chunk|
      stderr << chunk
      warn "      stderr: #{chunk}"
    }
  )
  raise "unexpected command exit code: #{result.exit_code}" unless result.success?
  raise "stdout callback did not receive expected output" unless stdout.include?("ags-stdout")
  raise "stderr callback did not receive expected output" unless stderr.include?("ags-stderr")

  puts "[3/5] Verifying file write and read..."
  path = "/tmp/e2b-ruby-ags-smoke.txt"
  content = "Tencent AGS via e2b-ruby\n"
  sandbox.files.write(path, content, user: "root")
  actual = sandbox.files.read(path, user: "root")
  raise "file round trip returned unexpected content" unless actual == content

  puts "[4/5] Verifying background process lifecycle..."
  background_handle = sandbox.commands.run("sleep 300", user: "root", background: true)
  raise "background command did not return a PID" unless background_handle.pid

  processes = sandbox.commands.list
  raise "background PID #{background_handle.pid} was not returned by commands.list" unless processes.any? { |process| (process["pid"] || process[:pid]).to_i == background_handle.pid }

  raise "failed to kill background PID #{background_handle.pid}" unless background_handle.kill

  background_handle = nil

  puts "[5/5] Tencent AGS compatibility smoke test passed."
rescue StandardError => e
  warn "Tencent AGS compatibility smoke test failed: #{e.class}: #{e.message}"
  exit 1
ensure
  background_handle&.kill
  if sandbox
    puts "      killing sandbox_id=#{sandbox.sandbox_id}"
    sandbox.kill
  end
end

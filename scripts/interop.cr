#!/usr/bin/env crystal
require "process"

root = File.expand_path("..", __DIR__)
Dir.cd(root)

unless Process.find_executable("crystal")
  STDERR.puts "interop: crystal is not installed or not on PATH"
  exit 1
end

if exe = Process.find_executable("zstd")
  version = IO::Memory.new
  version_err = IO::Memory.new
  Process.run(exe, ["--version"], output: version, error: version_err)
  puts "interop: using #{version.to_s.strip}"
else
  STDERR.puts "interop: zstd CLI not found; CLI interop tests will be skipped"
end

status = Process.run("crystal", ["spec", "spec/interop_spec.cr", *ARGV],
  input: Process::Redirect::Inherit, output: Process::Redirect::Inherit,
  error: Process::Redirect::Inherit)
exit status.exit_code

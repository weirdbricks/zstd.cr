#!/usr/bin/env crystal
# Pre-commit gate: no credential-shaped strings in the staged added lines,
# ameba must be clean and the compiler must print no warnings (deprecations
# included), over the whole repo, no exceptions. ameba does not see compiler
# warnings, so both run. Commits that touch no Crystal or shard files skip the
# Crystal gate. Enabled by `git config core.hooksPath .githooks`.
require "process"

SECRET_PATTERNS = /glpat-[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|xox[baprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----/

def capture(command : String, args : Array(String)) : Tuple(String, Process::Status)
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  status = Process.run(command, args, output: stdout, error: stderr)
  text = stdout.to_s
  text += stderr.to_s unless stderr.empty?
  {text, status}
end

def log_tail(text : String, count : Int32 = 40) : String
  lines = text.lines
  (lines.size > count ? lines[(lines.size - count)..] : lines).join("\n")
end

root, root_status = capture("git", ["rev-parse", "--show-toplevel"])
unless root_status.success?
  STDERR.puts "pre-commit: not inside a git repository"
  exit 1
end
Dir.cd(root.strip)

diff, diff_status = capture("git", ["diff", "--cached", "--unified=0", "--diff-filter=ACMR"])
unless diff_status.success?
  STDERR.puts "pre-commit: could not read staged diff"
  exit 1
end

hits = [] of String
file = ""
diff.each_line do |line|
  if line.starts_with?("+++ ")
    file = line[7..]? || line
    file = file.lchop("b/")
  elsif line.starts_with?("+") && !line.starts_with?("+++")
    snippet = line.size > 1 ? line[1, Math.min(line.size - 1, 120)] : ""
    hits << "#{file}: #{snippet}" if snippet.matches?(SECRET_PATTERNS)
  end
end
unless hits.empty?
  hits.first(20).each { |hit| puts hit }
  STDERR.puts "pre-commit: staged changes look like they carry real credentials."
  STDERR.puts "pre-commit: redact the value (rotate it first if it is real); --no-verify is for documented false positives only."
  exit 1
end

names, names_status = capture("git", ["diff", "--cached", "--name-only", "--diff-filter=ACMR"])
exit 0 unless names_status.success?
touches_crystal = names.lines.any? do |name|
  name.ends_with?(".cr") || name == "shard.yml" || name == "shard.lock" || name == ".ameba.yml" ||
    name.ends_with?("/shard.yml") || name.ends_with?("/shard.lock")
end
exit 0 unless touches_crystal

ameba = ENV.fetch("AMEBA", "ameba")
ameba_exe = Process.find_executable(ameba) || (File.exists?(ameba) ? ameba : nil)
if ameba_exe.nil?
  STDERR.puts "pre-commit: ameba not found (install it or set AMEBA=path)"
  exit 1
end

fail = false
stdout = IO::Memory.new
stderr = IO::Memory.new
status = Process.run(ameba_exe, ["--no-color"], output: stdout, error: stderr)
unless status.success?
  puts log_tail(stdout.to_s + stderr.to_s)
  STDERR.puts "pre-commit: ameba is not clean"
  fail = true
end

entries = ["src/zstd.cr", "spec/spec_helper.cr"]
entries.concat(Dir.glob("spec/*_spec.cr").sort)
entries << "bench/bench.cr" if File.exists?("bench/bench.cr")
entries << "bench/compare.cr" if File.exists?("bench/compare.cr")
entries << "scripts/interop.cr" if File.exists?("scripts/interop.cr")
entries << "scripts/pre_commit.cr" if File.exists?("scripts/pre_commit.cr")

entries.each do |entry|
  next unless File.exists?(entry)
  build_out = IO::Memory.new
  build_err = IO::Memory.new
  build_status = Process.run("crystal", [
    "build", "--no-codegen", "--warnings", "all", "--exclude-warnings", "lib",
    "--error-on-warnings", entry, "-o", File::NULL,
  ], output: build_out, error: build_err)
  next if build_status.success?
  puts log_tail(build_out.to_s + build_err.to_s)
  STDERR.puts "pre-commit: the compiler reported warnings or errors for #{entry}"
  fail = true
end

if fail
  STDERR.puts "pre-commit: fix every finding before committing (no exceptions)."
  exit 1
end
exit 0

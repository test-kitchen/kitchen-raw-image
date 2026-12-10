# frozen_string_literal: true

require "fileutils"
require "tmpdir"

def run(*argv, **options)
  abort "Failed: #{argv.first}" unless system(*argv, **options)
end

destination = File.realpath(ARGV.fetch(0))
Dir.mktmpdir("raw-image-root") do |root|
  container = IO.popen(%w[docker create ubuntu@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391], &:read).strip
  abort "Could not create test root container" unless $?.success?

  begin
    IO.popen(["docker", "export", container]) { |archive| run("sudo", "tar", "-xf", "-", "-C", root, in: archive) }
    abort "Could not export test root container" unless $?.success?

    run("sudo", "mkdir", "-p", *%w[boot opt run dev proc sys].map { |path| File.join(root, path) })
    run("sudo", "ln", "-sfn", "/usr/bin/dash", File.join(root, "bin/sh"))
    image = File.join(destination, "fixture.img")
    File.open(image, "wb") { |file| file.truncate(384 * 1024 * 1024) }
    IO.popen(["sfdisk", image], "w") { |fd| fd.write("label: gpt\nstart=2048, size=782336, type=linux\n") }
    abort "Could not partition fixture" unless $?.success?

    run("sudo", "mkfs.ext4", "-q", "-F", "-d", root, "-E", "offset=1048576", image, "97792")
    File.open(File.join(destination, "unsupported.img"), "wb") { |file| file.truncate(32 * 1024 * 1024) }
  ensure
    run("docker", "rm", container, out: File::NULL)
    run("sudo", "chown", "-hRP", "--", "#{Process.uid}:#{Process.gid}", root)
  end
end

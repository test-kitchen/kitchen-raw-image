# frozen_string_literal: true

require "fileutils"
require "tmpdir"

def run(*argv, **options)
  abort "Failed: #{argv.first}" unless system(*argv, **options)
end

destination = File.realpath(ARGV.fetch(0))
Dir.mktmpdir("raw-image-root") do |root|
  docker = %w[docker create]
  docker += ["--platform", ENV.fetch("RAW_IMAGE_TEST_PLATFORM")] if ENV["RAW_IMAGE_TEST_PLATFORM"]
  container = IO.popen([*docker, "ubuntu@sha256:168a88cc61bdd95c8f871e3903d4e0a525e340c2b28a70dadd6d1503ecc7c391"], &:read).strip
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

    # A Pi-style image has a FAT firmware partition before the Linux root.
    IO.popen(["sudo", "tee", File.join(root, "etc/fstab")], "w", out: File::NULL) do |file|
      file.write("LABEL=system-boot /boot/firmware vfat defaults 0 2\n")
    end
    abort "Could not write fixture fstab" unless $?.success?

    pi_image = File.join(destination, "pi-style.img")
    File.open(pi_image, "wb") { |file| file.truncate(416 * 1024 * 1024) }
    IO.popen(["sfdisk", pi_image], "w") do |fd|
      fd.write("label: dos\nstart=2048, size=65536, type=c\nstart=67584, size=782336, type=83\n")
    end
    abort "Could not partition Pi-style fixture" unless $?.success?

    run("mkfs.vfat", "-n", "system-boot", "--offset=2048", pi_image, "32768")
    run("sudo", "mkfs.ext4", "-q", "-F", "-d", root, "-E", "offset=34603008", pi_image, "97792")
    File.open(File.join(destination, "unsupported.img"), "wb") { |file| file.truncate(32 * 1024 * 1024) }
  ensure
    run("docker", "rm", container, out: File::NULL)
    run("sudo", "chown", "-hRP", "--", "#{Process.uid}:#{Process.gid}", root)
  end
end

#!/usr/bin/env ruby
# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "rbconfig"
require "tempfile"
require "timeout"
require "tmpdir"
require "yaml"

core, helper, source, unsupported, pi_image = ARGV
abort "usage: test/lifecycle.rb CORE HELPER_ID ROOT.img UNSUPPORTED.img [PI_STYLE.img]" unless unsupported

core, source, unsupported = [core, source, unsupported].map { |path| File.realpath(path) }
ENV["RUBYLIB"] = [File.expand_path("../lib", __dir__), File.join(core, "lib")].join(File::PATH_SEPARATOR)
$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require File.join(core, "lib/kitchen/errors")
require "kitchen/raw_image/helper"

def assert(condition, message)
  raise message unless condition
end

def sha(path)
  Digest::SHA256.file(path).hexdigest
end

def kitchen(core, work, action, env = {})
  argv = [RbConfig.ruby, File.join(core, "bin/kitchen"), action, "smoke"]
  system(env, *argv, chdir: work)
end

def metadata(helper, directory)
  Tempfile.create("metadata") do |output|
    result = helper.run(directory, "metadata", out: output)
    assert(result.success?, "could not read partition metadata")
    output.rewind
    JSON.parse(output.read)
  end
end

source_digest = sha(source)
platform = ENV.fetch("RAW_IMAGE_TEST_PLATFORM", "linux/arm64")
default_config = {
  "driver" => {
    "name" => "raw_image", "source" => source, "source_sha256" => source_digest, "root_partition" => 1,
    "helper_image" => helper, "helper_platform" => platform, "export" => "export.img.xz", "seal_recipe" => "seal.rb",
  },
  "transport" => { "name" => "raw_image" },
  "provisioner" => { "name" => "raw_image" },
  "platforms" => [{ "name" => "ubuntu" }],
  "suites" => [{ "name" => "smoke", "run_list" => ["recipe[smoke]"], "attributes" => { "fixture_content" => "Cinc wrote this" } }],
}
recipe = <<~CHEF
  file "/opt/converged" do
    content node["fixture_content"]
  end
  file "/opt/from-staging" do
    content File.read("/run/kitchen/work/cookbook-input.txt")
  end
CHEF

def verify_interrupted_export(core, work, env, ready, exported)
  previous = sha(exported)
  env = env.merge("RAW_IMAGE_TEST_MARKER" => ready)
  pid = Process.spawn(env, RbConfig.ruby, File.join(core, "bin/kitchen"), "package", "smoke", chdir: work)
  begin
    Timeout.timeout(30) { sleep 0.05 until File.exist?(ready) }
    Process.kill("INT", pid)
    _, status = Timeout.timeout(10) { Process.wait2(pid) }
    pid = nil
    assert(!status.success?, "interrupted package succeeded")
  ensure
    if pid
      Process.kill("TERM", pid)
      Process.wait(pid)
    end
  end
  assert(sha(exported) == previous, "interrupted package replaced the previous export")
  assert(Dir.glob("#{work}/.raw-image-*").empty?, "partial export remained")
  puts "PASS interrupted export preserved the previous output and removed the temporary file"
end

def verify_package_recovery(core, work, config)
  driver = config.fetch("driver")
  archive = driver.fetch("export")
  previous = sha(archive)
  yaml = File.join(work, "kitchen.yml")
  seal = File.join(work, "seal.rb")
  original = File.read(seal)
  disk = Dir.glob("#{work}/.kitchen/raw-image/*/disk.img").fetch(0)

  Dir.mktmpdir("bad-tar-", work) do |bin|
    # Simulate successful creation of bad archives and a stalled listing.
    File.write(File.join(bin, "tar"), <<~RUBY, mode: "w", perm: 0o755)
      #!#{RbConfig.ruby}
      ENV["PATH"] = ENV.fetch("ORIGINAL_PATH")
      if ARGV.include?("-tf") && ENV["RAW_IMAGE_TEST_MARKER"]
        File.write(ENV.fetch("RAW_IMAGE_TEST_MARKER"), "")
        sleep 60
      end
      if ARGV.include?("-cf")
        case ENV["BAD_ARCHIVE"]
        when "empty"
          print "\\0" * 1024
          exit
        when "wrong-disk"
          exec("tar", "-C", __dir__, "-cf", "-", "disk.img")
        end
      end
      exec("tar", *ARGV)
    RUBY
    File.write(File.join(bin, "disk.img"), "wrong bytes")
    env = { "PATH" => "#{bin}:#{ENV.fetch('PATH')}", "ORIGINAL_PATH" => ENV.fetch("PATH") }
    %w[empty wrong-disk].each do |failure|
      assert(!kitchen(core, work, "package", env.merge("BAD_ARCHIVE" => failure)), "accepted #{failure} tar")
      assert(sha(archive) == previous, "invalid tar changed the previous export")
      assert(Dir.glob("#{work}/.raw-image-*").empty?, "invalid temporary archive remained")
    end
    verify_interrupted_export(core, work, env, File.join(bin, "listing"), archive)
  end
  assert(kitchen(core, work, "package"), "archive failure required another converge")
  previous = sha(archive)

  File.write(seal, 'File.write("/partial-seal", "started"); raise "intentional seal failure"')
  before = sha(disk)
  File.write(yaml, YAML.dump(config.merge("driver" => driver.merge("export" => driver.fetch("source")))))
  assert(!kitchen(core, work, "package"), "source overwrite was allowed")
  assert(sha(disk) == before, "invalid destination ran the seal")

  File.write(yaml, YAML.dump(config))
  assert(!kitchen(core, work, "package"), "failed seal succeeded")
  assert(sha(disk) != before, "the failing seal did not modify the private disk")
  File.write(yaml, YAML.dump(config.merge("driver" => driver.merge("seal_recipe" => nil))))
  assert(!kitchen(core, work, "package"), "removing the recipe allowed a partially sealed export")
  assert(sha(archive) == previous, "failed seal changed the previous export")
  assert(sha(driver.fetch("source")) == driver.fetch("source_sha256"), "source changed during failed packaging")
  File.write(seal, original)
  File.write(yaml, YAML.dump(config))
  assert(kitchen(core, work, "converge"), "recovery converge failed")
  assert(kitchen(core, work, "package"), "successful converge did not restore packaging")
  puts "PASS invalid archive handling, seal failure and package recovery"
end

def verify_pi_layout(root, core, helper, platform, pi_image, default_config)
  pi_image = File.realpath(pi_image)
  before = sha(pi_image)
  pi_work = File.join(root, "pi-style")
  FileUtils.mkdir(pi_work)
  driver = default_config.fetch("driver").merge(
    "source" => pi_image, "source_sha256" => before, "root_partition" => 2,
    "export" => "pi.raw", "seal_recipe" => nil
  )
  config = default_config.merge("driver" => driver, "provisioner" => {
    "name" => "raw_image", "command" => "set -e; test ! -e /opt/cinc; echo firmware > /boot/firmware/custom.txt; echo root > /custom.txt",
  })
  kitchen_config = File.join(pi_work, "kitchen.yml")
  overlap = File.join(pi_work, "overlap.img")
  FileUtils.cp(pi_image, overlap)
  File.open(overlap, "r+b") do |disk|
    # Add an unselected MBR partition inside the known-good second partition.
    disk.seek(446 + 2 * 16)
    disk.write([0, 0, 0, 0, 0x83, 0, 0, 0, 70000, 1024].pack("C8V2"))
  end
  invalid_layout = driver.merge("source" => overlap, "source_sha256" => sha(overlap), "mounts" => { "/boot/firmware" => 1 })
  File.write(kitchen_config, YAML.dump(config.merge("driver" => invalid_layout)))
  assert(!kitchen(core, pi_work, "create"), "an overlapping omitted partition was accepted")
  puts "PASS rejected overlapping data partitions before mounting"

  File.write(kitchen_config, YAML.dump(config))
  assert(!kitchen(core, pi_work, "create"), "an omitted boot mount was accepted")

  driver["mounts"] = { "/boot/firmware" => 1 }
  File.write(kitchen_config, YAML.dump(config))
  assert(kitchen(core, pi_work, "create"), "Pi-style create failed")
  drifted = config.merge("driver" => driver.merge("mounts" => {}))
  File.write(kitchen_config, YAML.dump(drifted))
  assert(!kitchen(core, pi_work, "converge"), "a changed boot mount was accepted")
  File.write(kitchen_config, YAML.dump(config))
  assert(kitchen(core, pi_work, "converge"), "shell-only Pi-style converge failed")
  assert(kitchen(core, pi_work, "package"), "raw Pi-style package failed")
  assert(kitchen(core, pi_work, "destroy"), "Pi-style destroy failed")
  assert(sha(pi_image) == before, "Pi-style source changed")

  verify_dir = File.join(root, "pi-export")
  FileUtils.mkdir_p(File.join(verify_dir, "staging"))
  FileUtils.cp(File.join(pi_work, "pi.raw"), File.join(verify_dir, "disk.img"))
  mounted = Kitchen::RawImage::Helper.new(helper, 2, mounts: { "/boot/firmware" => 1 }, platform: platform)
  result = mounted.run(verify_dir, "execute", 'test "$(cat /boot/firmware/custom.txt)" = firmware && test "$(cat /custom.txt)" = root')
  assert(result.success?, "boot and root changes did not reach their partitions")
  puts "PASS separate FAT firmware, root partition 2, shell-only convergence and raw export"
end

Dir.mktmpdir("raw-image-lifecycle-", File.dirname(source)) do |root|
  if ENV["RAW_IMAGE_TEST_SHELL_ONLY"] == "true"
    abort "Supply a Pi-style fixture for shell-only verification" unless pi_image
    verify_pi_layout(root, core, helper, platform, pi_image, default_config)
    next
  end

  cases = {
    "bad-digest" => { "source_sha256" => "0" * 64 },
    "unsupported" => { "source" => unsupported, "source_sha256" => sha(unsupported) },
    "wrong-partition" => { "root_partition" => 2 },
  }
  cases.each do |name, overrides|
    work = File.join(root, name)
    FileUtils.mkdir(work)
    config = default_config.merge("driver" => default_config.fetch("driver").merge(overrides))
    File.write(File.join(work, "kitchen.yml"), YAML.dump(config))
    assert(!kitchen(core, work, "create"), "#{name} was accepted")
    assert(Dir.glob("#{work}/.kitchen/raw-image/*/disk.img").empty?, "#{name} retained a partial work image")
  end
  puts "PASS bad digest, unsupported layout and wrong partition"

  work = File.join(root, "lifecycle")
  FileUtils.mkdir(work)
  upload = File.join(work, "input.txt")
  File.write(upload, "uploaded fixture")
  staged = File.join(work, "staged.txt")
  File.write(staged, "cookbook input")
  default_config.fetch("provisioner")["uploads"] = { upload => "/opt/output.txt", staged => "/run/kitchen/work/cookbook-input.txt" }
  File.write(File.join(work, "kitchen.yml"), YAML.dump(default_config))
  cookbook = File.join(work, "data/cookbooks/smoke")
  FileUtils.mkdir_p(File.join(cookbook, "recipes"))
  File.write(File.join(cookbook, "metadata.rb"), "name 'smoke'\nversion '0.1.0'\n")
  recipe_path = File.join(cookbook, "recipes/default.rb")
  File.write(recipe_path, recipe)
  File.write(File.join(work, "seal.rb"), 'File.write("/sealed", "")')
  assert(kitchen(core, work, "create"), "create failed")
  assert(kitchen(core, work, "converge"), "converge failed")
  assert(kitchen(core, work, "package"), "package failed")

  exported = File.join(work, "export.img.xz")
  previous = sha(exported)
  image_helper = Kitchen::RawImage::Helper.new(helper, 1, platform: platform)
  input_dir = File.join(root, "source")
  result_dir = File.join(root, "result")
  [input_dir, result_dir].each { |dir| FileUtils.mkdir_p(File.join(dir, "staging")) }
  File.link(source, File.join(input_dir, "disk.img"))
  File.open(File.join(result_dir, "disk.img"), "wb") do |raw|
    assert(system("xz", "-dc", "--", exported, out: raw), "export did not decompress")
  end
  assert(metadata(image_helper, input_dir) == metadata(image_helper, result_dir), "bytes outside the root partition changed")
  assert(sha(source) == source_digest, "input changed")
  puts "PASS create, Cinc converge, seal, export, source digest and partition/bootloader bytes"

  tar_path = File.join(work, "export.tar")
  config = default_config.merge("driver" => default_config.fetch("driver").merge("export" => tar_path))
  File.write(File.join(work, "kitchen.yml"), YAML.dump(config))
  assert(kitchen(core, work, "package", "TAR_OPTIONS" => "--exclude=disk.img"), "tar package failed")
  tar_env = { "TAR_OPTIONS" => nil }
  members = IO.popen(tar_env, ["tar", "-tf", tar_path], &:read)
  assert($?.success? && members.lines.map(&:strip) == ["disk.img"], "tar must contain the raw disk image")
  tar_disk = File.join(root, "tar-disk.img")
  File.open(tar_disk, "wb") { |file| assert(system(tar_env, "tar", "-xOf", tar_path, "disk.img", out: file), "tar extraction failed") }
  assert(sha(tar_disk) == sha(Dir.glob("#{work}/.kitchen/raw-image/*/disk.img").fetch(0)), "tar disk differs from the sealed image")
  File.unlink(tar_disk)
  verify_package_recovery(core, work, config)
  File.write(File.join(work, "kitchen.yml"), YAML.dump(default_config))
  puts "PASS package exported a usable tar containing the sealed disk"

  result = image_helper.run(result_dir, "exec", "/opt/cinc/embedded/bin/ruby", "-e",
    'abort unless File.read("/opt/converged") == "Cinc wrote this" && File.read("/opt/from-staging") == "cookbook input" &&
      File.read("/opt/output.txt") == "uploaded fixture" && File.file?("/sealed")')
  assert(result.success?, "convergence or sealing did not reach the export")

  result = image_helper.run(result_dir, "exec", "/opt/cinc/embedded/bin/ruby", "-e",
    'File.write("/etc/fstab.real", "storage /boot ext4 defaults 0 2\n");
      File.unlink("/etc/fstab") if File.exist?("/etc/fstab");
      File.symlink("/etc/fstab.real", "/etc/fstab")')
  assert(result.success?, "could not set up symlinked fstab")
  assert(!image_helper.run(result_dir, "inspect").success?, "symlinked fstab allowed a separate /boot")
  puts "PASS symlinked fstab still enforces the single-root layout"

  shim_dir = File.join(work, "shim")
  FileUtils.mkdir(shim_dir)
  ready = File.join(work, "compressing")
  File.write(File.join(shim_dir, "xz"), <<~RUBY, mode: "w", perm: 0o755)
    #!#{RbConfig.ruby}
    print "partial export"
    File.write(ENV.fetch("RAW_IMAGE_TEST_MARKER"), "")
    sleep 60
  RUBY
  env = { "PATH" => "#{shim_dir}:#{ENV.fetch('PATH')}" }
  verify_interrupted_export(core, work, env, ready, exported)

  alternate = File.join(root, "alternate.img")
  File.link(source, alternate)
  [{ "source" => alternate }, { "source_sha256" => "0" * 64 }].each do |change|
    config = default_config.merge("driver" => default_config.fetch("driver").merge(change))
    File.write(File.join(work, "kitchen.yml"), YAML.dump(config))
    assert(!kitchen(core, work, "converge"), "changed input was accepted")
    assert(sha(exported) == previous, "changed input replaced the previous export")
  end
  File.write(File.join(work, "kitchen.yml"), YAML.dump(default_config))
  puts "PASS source path and checksum drift rejected"

  File.write(recipe_path, 'raise "intentional convergence failure"')
  assert(!kitchen(core, work, "converge"), "failing convergence succeeded")
  assert(!kitchen(core, work, "package"), "failed work was packaged")
  private_image = Dir.glob("#{work}/.kitchen/raw-image/*/disk.img").fetch(0)
  assert(File.file?(private_image), "failed work image was removed")
  assert(sha(exported) == previous, "convergence failure replaced the previous export")
  puts "PASS convergence failure preserved the previous output and private work image"

  assert(kitchen(core, work, "destroy"), "destroy failed")
  assert(!File.exist?(private_image), "destroy retained the work image")
  assert(sha(exported) == previous && File.file?(tar_path), "destroy removed an export")
  puts "PASS destroy removed the private image and retained the export"

  # The compressed source takes a different checksum and copy path.
  compressed_work = File.join(root, "compressed")
  FileUtils.mkdir(compressed_work)
  config = default_config.merge("driver" => default_config.fetch("driver").merge("source" => exported, "source_sha256" => previous))
  File.write(File.join(compressed_work, "kitchen.yml"), YAML.dump(config))
  assert(kitchen(core, compressed_work, "create"), "compressed input was rejected")
  assert(kitchen(core, compressed_work, "destroy"), "compressed work image could not be destroyed")
  assert(sha(exported) == previous, "compressed input changed")

  mounts = IO.popen(["docker", "ps", "-a", "--no-trunc", "--filter", "name=^kitchen-raw-image-",
                    "--format", "{{.Mounts}}"], &:read)
  assert($?.success? && !mounts.include?(File.basename(root)), "a fixture helper container leaked")
  loops = IO.popen(["docker", "run", "--rm", "--entrypoint", "/bin/bash", helper, "-c",
                    "cat /sys/block/loop*/loop/backing_file 2>/dev/null || true"], &:read)
  assert($?.success? && !loops.include?(File.basename(root)), "a fixture loop device leaked")
  puts "PASS compressed input and helper/loop cleanup"

  verify_pi_layout(root, core, helper, platform, pi_image, default_config) if pi_image
end

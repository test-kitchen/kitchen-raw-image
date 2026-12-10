# frozen_string_literal: true

require "digest"
require "fileutils"
require "json"
require "open3"

class ImageHelper
  DISK = "/disk.img"
  ROOT = "/rootfs"
  STAGING = "/staging"
  CINC = "/opt/cinc"
  RUNTIME = "/run/kitchen"
  RUBY = "#{CINC}/embedded/bin/ruby"

  def initialize(operation, partition)
    @operation = operation
    @partition = partition
    @mounts = []
  end

  def run(args)
    start, length = geometry
    prepare_devices
    Dir.mkdir(ROOT)
    options = "loop,offset=#{start},sizelimit=#{length}"
    options += ",ro,noload" if %w[inspect metadata].include?(@operation)
    mount(ROOT, "-t", "ext4", "-o", options, DISK)
    validate_root
    case @operation
    when "inspect" then nil
    when "metadata" then metadata(start, length)
    else
      prepare_chroot
      dispatch(args)
    end
  ensure
    cleanup
  end

  private

  def command(*argv)
    raise "Failed: #{argv.first}" unless system(*argv)
  end

  def capture(*argv)
    output, status = Open3.capture2(*argv)
    raise "Failed: #{argv.first}" unless status.success?

    output
  end

  def geometry
    table = JSON.parse(capture("sfdisk", "--json", DISK)).fetch("partitiontable")
    parts = table.fetch("partitions")
    unless %w[dos gpt].include?(table["label"]) && table["unit"] == "sectors" &&
        table["sectorsize"] == 512 && parts.size == 1 && parts.first["node"] == "#{DISK}#{@partition}"
      raise "Expected a single MBR or GPT root partition at index #{@partition}"
    end
    offset, length = parts.first.values_at("start", "size").map { |value| Integer(value) * 512 }
    raise "Unsupported partition geometry" unless offset.positive? && length.positive? && offset + length <= File.size(DISK)

    type = capture("blkid", "-p", "-O", offset.to_s, "-S", length.to_s, "-s", "TYPE", "-o", "value", DISK)
    raise "Root partition is not ext4" unless type.strip == "ext4"

    [offset, length]
  end

  def prepare_devices
    command("mknod", "-m", "0600", "/dev/loop-control", "c", "10", "237") unless File.chardev?("/dev/loop-control")
    256.times do |minor|
      path = "/dev/loop#{minor}"
      command("mknod", "-m", "0600", path, "b", "7", minor.to_s) unless File.blockdev?(path)
    end
  end

  def mount(target, *args)
    command("mount", *args, target)
    @mounts << target
  end

  def guest_path(path)
    pending = path.split("/").reject(&:empty?)
    resolved = []
    links = 0
    until pending.empty?
      name = pending.shift
      next if name == "."
      if name == ".."
        resolved.pop
        next
      end
      candidate = File.join(ROOT, *resolved, name)
      if File.symlink?(candidate)
        links += 1
        raise "Too many guest symlinks" if links > 40

        target = File.readlink(candidate)
        resolved.clear if target.start_with?("/")
        pending = target.split("/").reject(&:empty?) + pending
      else
        File.lstat(candidate)
        resolved << name
      end
    end
    File.join(ROOT, *resolved)
  end

  def validate_root
    raise "Root partition must contain /boot" unless File.directory?("#{ROOT}/boot") && !File.symlink?("#{ROOT}/boot")

    raise "Only ARM64 Linux images are supported" unless capture("readelf", "-h", guest_path("/bin/sh")).match?(/Machine:\s+AArch64$/)

    fstab = begin
      guest_path("/etc/fstab")
    rescue Errno::ENOENT
      return
    end
    raise "Guest fstab must be a regular file" unless File.file?(fstab)

    if File.foreach(fstab).any? { |line| !line.lstrip.start_with?("#") && %w[/boot /boot/efi].include?(line.split[1]) }
      raise "Separate boot filesystems are unsupported"
    end
  end

  def range_hash(offset, length)
    digest = Digest::SHA256.new
    File.open(DISK, "rb") do |disk|
      disk.seek(offset)
      while length.positive?
        chunk = disk.read([length, 1024 * 1024].min)
        raise "Short image read" unless chunk

        digest.update(chunk)
        length -= chunk.bytesize
      end
    end
    digest.hexdigest
  end

  def metadata(start, length)
    size = File.size(DISK)
    puts JSON.generate(image_bytes: size, start_bytes: start, root_bytes: length,
      prefix_sha256: range_hash(0, start), suffix_sha256: range_hash(start + length, size - start - length))
  end

  def prepare_chroot
    %w[opt run dev proc sys].each do |path|
      guest = "#{ROOT}/#{path}"
      raise "Missing Linux mount directory /#{path}" unless File.directory?(guest) && !File.symlink?(guest)
    end

    runtime = "#{ROOT}#{CINC}"
    marker = "#{STAGING}/.cinc-mountpoint"
    if File.exist?(runtime) || File.symlink?(runtime)
      unless File.file?(marker) && File.directory?(runtime) && !File.symlink?(runtime)
        raise "Guest already contains #{CINC}"
      end
      Dir.rmdir(runtime)
    end
    FileUtils.touch(marker)
    Dir.mkdir(runtime)
    @runtime = runtime
    mount(runtime, "--bind", CINC)
    command("mount", "-o", "remount,bind,ro,nosuid,nodev", runtime)

    mount("#{ROOT}/run", "-t", "tmpfs", "-o", "mode=0755,nosuid,nodev", "tmpfs")
    resolver = "#{ROOT}/run/systemd/resolve"
    FileUtils.mkdir_p([resolver, "#{ROOT}#{RUNTIME}"])
    FileUtils.cp("/usr/local/lib/kitchen/guest_cinc.rb", "#{ROOT}/run/guest_cinc.rb")
    stat = File.stat(STAGING)
    @staging_owner = "#{stat.uid}:#{stat.gid}"
    mount("#{ROOT}#{RUNTIME}", "--bind", STAGING)
    %w[resolv.conf stub-resolv.conf].each { |name| FileUtils.cp("/etc/resolv.conf", "#{resolver}/#{name}") }
    path = "#{ROOT}/etc/resolv.conf"
    mount(path, "--bind", "/etc/resolv.conf") if File.file?(path) && File.realpath(path) == path

    mount("#{ROOT}/dev", "-t", "tmpfs", "-o", "mode=0755,nosuid", "tmpfs")
    { "null" => 3, "zero" => 5, "full" => 7, "random" => 8, "urandom" => 9 }.each do |name, minor|
      command("mknod", "-m", "0666", "#{ROOT}/dev/#{name}", "c", "1", minor.to_s)
    end
    File.symlink("/proc/self/fd", "#{ROOT}/dev/fd")
    %w[proc sysfs].zip(%w[proc sys]).each do |type, path|
      mount("#{ROOT}/#{path}", "-t", type, "-o", "ro,nosuid,nodev,noexec", type)
    end
  end

  def guest(*argv)
    command("setpriv", "--bounding-set=-sys_admin,-mknod", "chroot", ROOT, *argv)
  end

  def dispatch(args)
    case @operation
    when "execute"
      guest("/bin/sh", "-c", args.fetch(0))
    when "exec"
      guest(*args)
    when "converge"
      guest(RUBY, "/run/guest_cinc.rb", *args)
    when "upload"
      incoming, remote = args
      unless incoming&.match?(/\A\.upload-[^\/]+\z/) && remote&.start_with?("/")
        raise "Invalid upload path"
      end
      source = "#{RUNTIME}/#{incoming}"
      entries = Dir.children("#{STAGING}/#{incoming}")
      if entries.one? && !File.directory?("#{STAGING}/#{incoming}/#{entries.first}") && !remote.end_with?("/")
        guest("mkdir", "-p", "--", File.dirname(remote))
        guest("cp", "-a", "--", "#{source}/#{entries.first}", remote)
      else
        guest("mkdir", "-p", "--", remote)
        guest("cp", "-a", "--", "#{source}/.", remote)
      end
    else
      raise "Unknown helper operation: #{@operation}"
    end
  end

  def cleanup
    ok = !@staging_owner || system("chown", "-hRP", "--", @staging_owner, STAGING)
    @mounts.reverse_each do |target|
      if target == ROOT && @runtime && File.directory?(@runtime) && !@runtime_mounted
        begin
          Dir.rmdir(@runtime)
          FileUtils.rm_f("#{STAGING}/.cinc-mountpoint")
        rescue SystemCallError => e
          warn e.message
          ok = false
        end
      end
      unless system("umount", target)
        @runtime_mounted = true if target == @runtime
        ok = false
      end
    end
    raise "Image cleanup failed" unless ok
  end
end

ENV["LC_ALL"] = "C"
%w[HUP INT TERM].each { |signal| Signal.trap(signal) { raise SignalException, signal } }
begin
  ImageHelper.new(*ARGV.shift(2)).run(ARGV)
rescue StandardError => e
  warn e.message
  exit 1
end
